package Slim::Player::Protocols::DASH;

# Lyrion Music Server Copyright 2026 Lyrion Community.
# This program is free software; you can redistribute it and/or
# modify it under the terms of the GNU General Public License,
# version 2.

=head1 NAME

Slim::Player::Protocols::DASH - play a static FLAC MPEG-DASH manifest as a FLAC stream

=head1 DESCRIPTION

A stream source for protocol handlers of services that deliver lossless audio
as a static MPEG-DASH manifest with one FLAC representation (e.g. TIDAL
Hi-Res). It downloads the segments with the server's own asynchronous HTTP
client and returns a plain FLAC stream from C<sysread>: the FLAC metadata from
the initialization segment, then the FLAC frames of each media segment.

Nothing is run outside the server process. The stream's format is C<flc>, so
the existing FLAC rules in convert.conf apply: native FLAC playback, or
decoding / transcoding for players that need it.

A service plugin uses it from its own protocol handler:

	sub new {
		my ($class, $args) = @_;

		if (my $manifest = $args->{song}->pluginData('dashManifest')) {
			return Slim::Player::Protocols::DASH->new({
				%$args,
				manifest    => $manifest,      # the MPD document, and/or
				manifestUrl => $manifestUrl,   # where to load it from / resolve relative URLs
			});
		}

		return $class->SUPER::new($args);
	}

	# for DASH songs, delegate these to Slim::Player::Protocols::DASH:
	#   canDirectStreamSong   - 0, the player can't fetch the segments itself
	#   getSeekData           - keeps the requested time
	#   getSeekDataByPosition - undef, a reconnect then seeks by time

The plugin reports the format as C<flc> (C<formatOverride>) and keeps setting
the duration and other track details as it does today.

Seeking: C<getSeekData> keeps the requested time; C<new> starts at the
segment that contains it, and the first FLAC frame played is the one holding
that time. The song's start offset is set to where the audio really starts
(the frame's start, or the segment's if the frames can't be matched), so the
displayed position matches the audio.

Errors: a manifest that can't be played makes C<new> return undef. A segment
that fails to download or parse is retried; if it still fails, the stream
ends after the audio already buffered (C<sysread> returns 0), like any other
stream that breaks off. The FLAC header is only handed out together with the
first frames, so if the stream fails before any audio (manifest, init or
first media segment), nothing has been read and C<sysread> returns an error
(C<$!> -1, as C<Slim::Player::Pipeline> does): the server then marks the song
as failed, also when it is transcoded.

=cut

use strict;

use base qw(IO::Handle);

use HTTP::Request;
use IO::Select;
use Scalar::Util qw(weaken);
use Time::HiRes;
use URI;

use Slim::Networking::Async::HTTP;
use Slim::Networking::SimpleAsyncHTTP;
use Slim::Utils::DASH;
use Slim::Utils::Errno;
use Slim::Utils::Log;
use Slim::Utils::Timers;

use constant SEGMENTS_AHEAD  => 2;                  # segments buffered ahead of the reader
use constant RETRIES         => 2;                  # retries per segment before giving up
use constant RETRY_DELAY     => 1;                  # seconds
use constant TIMEOUT         => 10;                 # seconds without data before a request fails
use constant MAX_SEGMENT     => 32 * 1024 * 1024;   # refuse larger segments (and init segments)
use constant MAX_IDLE        => 30;                 # seconds a connection may sit unused and still be reused

my $log = logger('player.streaming.remote');

sub isAudio { 1 }

sub isRemote { 1 }

sub contentType { 'flc' }

sub canSeek { 1 }

sub canDirectStream { 0 }

sub canDirectStreamSong { 0 }

sub getSeekData {
	my ($class, $client, $song, $newtime) = @_;
	return { timeOffset => $newtime };
}

# A byte position can't be mapped back into the segment stream. Returning
# nothing makes the server resume a reconnecting player by time instead.
sub getSeekDataByPosition { undef }

=head2 new( { song => $song, manifest => $xml, manifestUrl => $url, ... } )

Returns the stream, or undef if the manifest can't be used. C<manifest> is
optional when C<manifestUrl> is given; the manifest is then downloaded first.

=cut

sub new {
	my ($class, $args) = @_;

	my $song = $args->{song};
	my $manifestUrl = $args->{manifestUrl};

	if (!defined $args->{manifest} && !$manifestUrl) {
		$log->error('DASH stream needs a manifest or a manifest URL');
		return;
	}

	my $self = $class->SUPER::new;

	${*$self}{dash} = {
		song       => $song,
		queue      => [],        # FLAC data ready to be read
		next       => undef,     # index of the next segment to fetch, -1 is the init segment
		fetching   => 0,
		tries      => 0,
		done       => 0,         # no more data will come
		timeOffset => ($song && $song->seekdata) ? ($song->seekdata->{timeOffset} || 0) : 0,
	};

	weaken(${*$self}{dash}->{song}) if $song;

	if (defined $args->{manifest}) {
		return unless $self->_setManifest($args->{manifest}, $manifestUrl);
		$self->_fill;
	}
	else {
		$self->_loadManifest($manifestUrl);
	}

	return $self;
}

sub bitrate {
	my $self = shift;
	my $plan = ${*$self}{dash}->{plan} || return;
	return $plan->{bandwidth};
}

sub sysread {
	my $self = $_[0];
	my $chunkSize = $_[2] || 32768;
	my $state = ${*$self}{dash};

	my $queue = $state->{queue};

	if (@$queue) {
		$_[1] = substr($queue->[0], 0, $chunkSize, '');
		shift @$queue unless length $queue->[0];
		$state->{delivered} = 1;

		$self->_fill;
		return length $_[1];
	}

	$_[1] = '';

	# failed before any audio: an error, so the song is marked as failed
	if ($state->{failed} && !$state->{delivered}) {
		$! = -1;
		return undef;
	}

	# the end, or the stream failed after some audio (logged where it happened)
	return 0 if $state->{done};

	# nothing buffered yet. EINTR makes the streaming code come back shortly.
	$self->_fill;
	$! = EINTR;
	return undef;
}

sub close {
	my $self = shift;
	my $state = ${*$self}{dash} || return 1;

	return 1 if $state->{closed};

	$state->{closed} = 1;
	$state->{done}   = 1;
	$state->{queue}  = [];
	delete @$state{qw(header failed)};

	Slim::Utils::Timers::killTimers($self, \&_fetch);

	if (my $http = delete $state->{http}) {
		$http->disconnect;
	}

	return 1;
}

sub DESTROY {
	my $self = shift;
	$self->close;
}

sub _setManifest {
	my ($self, $xml, $url) = @_;
	my $state = ${*$self}{dash};

	my ($plan, $error) = Slim::Utils::DASH::parseManifest($xml, $url);

	if (!$plan) {
		$log->error("Can't play DASH stream: $error");
		return;
	}

	$state->{plan} = $plan;

	# the manifest knows the exact duration; without one the server can't seek
	if ((my $song = $state->{song}) && $plan->{duration}) {
		$song->duration($plan->{duration}) unless $song->duration;
	}

	my $first = Slim::Utils::DASH::segmentForTime($plan, $state->{timeOffset});
	$state->{next} = -1;
	$state->{first} = $first;

	# start position is the start of the segment we start with; moved to the
	# first frame played once that segment is in (_gotSegment)
	if ($state->{timeOffset} && (my $song = $state->{song})) {
		my $segment = $plan->{segments}->[$first];
		$song->startOffset($segment ? $segment->{start} : $plan->{duration});
	}

	main::INFOLOG && $log->is_info && $log->info(sprintf(
		"DASH stream with %d segments, %.1fs, starting with segment %d",
		scalar @{ $plan->{segments} }, $plan->{duration}, $first
	));

	return 1;
}

sub _loadManifest {
	my ($self, $url) = @_;

	my $state = ${*$self}{dash};
	$state->{fetching} = 1;

	weaken(my $weak = $self);

	Slim::Networking::SimpleAsyncHTTP->new(
		sub {
			my $http = shift;
			my $self = $weak || return;
			my $state = ${*$self}{dash};
			return if $state->{closed};

			$state->{fetching} = 0;

			if (!$self->_setManifest($http->content, $url)) {
				$state->{failed} = $state->{done} = 1;
				return;
			}

			$self->_fill;
		},
		sub {
			my ($http, $error) = @_;
			my $self = $weak || return;
			my $state = ${*$self}{dash};
			return if $state->{closed};

			$log->error("Can't load DASH manifest: $error");
			$state->{fetching} = 0;
			$state->{failed} = $state->{done} = 1;
		},
		{ timeout => TIMEOUT },
	)->get($url);
}

# Start the next download, if there is room in the buffer.
sub _fill {
	my $self = shift;
	my $state = ${*$self}{dash};

	return if $state->{fetching} || $state->{done} || !$state->{plan};
	return if @{ $state->{queue} } >= SEGMENTS_AHEAD;

	$self->_fetch;
}

sub _fetch {
	my $self = shift;
	my $state = ${*$self}{dash};

	return if $state->{closed};

	my $plan = $state->{plan};
	my $index = $state->{next};

	if ($index >= @{ $plan->{segments} }) {
		main::INFOLOG && $log->info('DASH stream complete');
		# seeked to the very end: the header is all there is
		push @{ $state->{queue} }, delete $state->{header} if defined $state->{header};
		$state->{done} = 1;
		return;
	}

	my $url = $index < 0 ? $plan->{init} : $plan->{segments}->[$index]->{url};
	my $limit = $state->{limit} = _segmentLimit($plan, $index);

	$state->{fetching} = 1;

	weaken(my $weak = $self);

	# Async::HTTP rather than SimpleAsyncHTTP, so a download can be aborted
	# on close, and an oversized one stops early (readLimit). With HTTP/1.1
	# the connection stays open after a segment and the next one reuses it.
	my $http = $state->{http};
	if ($http && (Time::HiRes::time() - ($state->{lastUse} || 0) > MAX_IDLE || !_canReuse($http, $url))) {
		$http->disconnect;
		undef $http;
	}
	$http = $state->{http} = $http || Slim::Networking::Async::HTTP->new;
	my $reused = $http->socket ? 1 : 0;

	my $request = HTTP::Request->new(GET => $url);
	$request->protocol('HTTP/1.1');

	$http->send_request({
		request   => $request,
		Timeout   => TIMEOUT,
		readLimit => $limit + 1,
		onBody    => sub {
			my $http = shift;
			# the socket refers back to $http: close it if nobody will
			my $self = $weak || return $http->disconnect;
			${*$self}{dash}->{lastUse} = Time::HiRes::time();
			$self->_gotSegment($http);
		},
		onError   => sub {
			my ($http, $error) = @_;
			my $self = $weak || return;

			# a reused connection failed before any response (closed by the
			# server, or silently dropped): try again at once on a new one
			if ($reused && !$http->response && !${*$self}{dash}->{closed}) {
				main::INFOLOG && $log->info("DASH reused connection failed ($error), reconnecting");
				delete ${*$self}{dash}->{http};
				return $self->_fetch;
			}

			$self->_failed($error);
		},
	});
}

# An open connection can be reused for the next segment if it goes to the
# same server and has nothing to read: a closed connection is readable (EOF),
# and data left over in a buffer would be taken for the next response.
sub _canReuse {
	my ($http, $url) = @_;

	my $socket = $http->socket || return 0;
	my $last = $http->request && $http->request->uri;
	my $next = URI->new($url);

	return 0 unless $last && $last->scheme eq $next->scheme
		&& lc($last->host) eq lc($next->host) && $last->port == $next->port;

	return 0 if $socket->_rbuf_length || ($socket->can('pending') && $socket->pending);
	return !IO::Select->new($socket)->can_read(0);
}

sub _gotSegment {
	my ($self, $http) = @_;
	my $state = ${*$self}{dash};

	return if $state->{closed};

	my $response = $http->response;
	my $dataRef  = $response->content_ref;
	my $length   = $dataRef ? length $$dataRef : 0;

	if ($length > $state->{limit}) {
		return $self->_failed("segment is too large (over $state->{limit} bytes, manifest bandwidth $state->{plan}->{bandwidth})", 1);
	}

	# a stalled download is handed back with what was read so far
	my $expected = $response->headers->content_length;
	if (defined $expected && $length < $expected) {
		return $self->_failed("incomplete download ($length of $expected bytes)");
	}

	my ($data, $error);
	my $isInit = $state->{next} < 0;

	if ($isInit) {
		my $info;
		($data, $info) = Slim::Utils::DASH::flacHeader($dataRef ? $$dataRef : undef, $state->{first} > 0 || $state->{timeOffset});
		defined $data ? ($state->{timescale} = $info->{timescale}) : ($error = $info);

		# continue with the segment we seeked to
		$state->{next} = $state->{first} - 1 if defined $data;
	}
	else {
		($data, $error) = Slim::Utils::DASH::flacFrames($dataRef ? $$dataRef : undef);

		# the segment we seeked into: start with the frame at the seek position
		my $segment = $state->{plan}->{segments}->[$state->{first}];
		if (defined $data && $state->{timeOffset} && $state->{next} == $state->{first} && !$state->{trimmed}++ && $segment) {
			my $skipped;
			($data, $skipped) = Slim::Utils::DASH::skipFrames($dataRef, $data, $state->{timeOffset} - $segment->{start}, $state->{timescale});
			$state->{song}->startOffset($segment->{start} + $skipped) if $skipped && $state->{song};
		}
	}

	return $self->_failed($error) unless defined $data;

	# the header goes out with the first frames
	if ($isInit) {
		$state->{header} = $data;
	}
	else {
		$data = delete($state->{header}) . $data if defined $state->{header};
		push @{ $state->{queue} }, $data;
	}

	$state->{next}++;
	$state->{tries} = 0;
	$state->{fetching} = 0;

	$self->_fill;
}

# Largest size accepted for a segment: four times what the manifest's
# bandwidth gives for its duration plus 1 MB, never more than MAX_SEGMENT.
sub _segmentLimit {
	my ($plan, $index) = @_;

	my $segment = $index >= 0 ? $plan->{segments}->[$index] : undef;
	my $bandwidth = $plan->{bandwidth};
	return MAX_SEGMENT unless $segment && defined $bandwidth && $bandwidth =~ /^\d+$/ && $bandwidth > 0
		&& $segment->{duration} && $segment->{duration} > 0;

	my $limit = int(4 * $bandwidth / 8 * $segment->{duration}) + 1024 * 1024;
	return $limit < MAX_SEGMENT ? $limit : MAX_SEGMENT;
}

sub _failed {
	my ($self, $error, $final) = @_;
	my $state = ${*$self}{dash};

	return if $state->{closed};

	# start the next try on a new connection
	if (my $http = delete $state->{http}) {
		$http->disconnect;
	}

	my $what = $state->{next} < 0 ? 'init segment' : "segment $state->{next}";

	if (!$final && ++$state->{tries} <= RETRIES) {
		$log->warn("DASH $what failed ($error), retrying");
		Slim::Utils::Timers::setTimer($self, Time::HiRes::time() + RETRY_DELAY, \&_fetch);
		return;
	}

	$log->error("DASH stream failed at $what: $error");

	$state->{fetching} = 0;
	$state->{failed} = $state->{done} = 1;
}

1;
