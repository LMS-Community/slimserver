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
that fails to download or parse is retried; if it still fails, C<sysread>
reports an error (EIO), so the server treats it as a failed stream rather
than the end of the track.

=cut

use strict;

use base qw(IO::Handle);

use HTTP::Request;
use POSIX qw(EIO);
use Scalar::Util qw(weaken);
use Time::HiRes;

use Slim::Networking::Async::HTTP;
use Slim::Networking::SimpleAsyncHTTP;
use Slim::Utils::DASH;
use Slim::Utils::Errno;
use Slim::Utils::Log;
use Slim::Utils::Timers;

use constant SEGMENTS_AHEAD  => 2;                  # segments buffered ahead of the reader
use constant RETRIES         => 2;                  # retries per segment before giving up
use constant RETRY_DELAY     => 1;                  # seconds
use constant TIMEOUT         => 30;                 # seconds per request
use constant MAX_SEGMENT     => 64 * 1024 * 1024;   # refuse larger segments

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
		error      => 0,         # ... because the stream failed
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

		$self->_fill;
		return length $_[1];
	}

	$_[1] = '';

	if ($state->{error}) {
		$! = EIO;
		return undef;
	}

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
				$state->{error} = $state->{done} = 1;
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
			$state->{error} = $state->{done} = 1;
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
		$state->{done} = 1;
		return;
	}

	my $url = $index < 0 ? $plan->{init} : $plan->{segments}->[$index]->{url};

	$state->{fetching} = 1;

	weaken(my $weak = $self);

	# Async::HTTP rather than SimpleAsyncHTTP, so a download can be aborted
	# on close, and an oversized one stops early (readLimit).
	my $http = $state->{http} = Slim::Networking::Async::HTTP->new;

	$http->send_request({
		request   => HTTP::Request->new(GET => $url),
		Timeout   => TIMEOUT,
		readLimit => MAX_SEGMENT + 1,
		onBody    => sub {
			my $http = shift;
			my $self = $weak || return;
			$self->_gotSegment($http);
		},
		onError   => sub {
			my ($http, $error) = @_;
			my $self = $weak || return;
			$self->_failed($error);
		},
	});
}

sub _gotSegment {
	my ($self, $http) = @_;
	my $state = ${*$self}{dash};

	return if $state->{closed};

	delete $state->{http};

	my $response = $http->response;
	my $dataRef  = $response->content_ref;
	my $length   = $dataRef ? length $$dataRef : 0;

	if ($length > MAX_SEGMENT) {
		return $self->_failed('segment is too large', 1);
	}

	# a stalled download is handed back with what was read so far
	my $expected = $response->headers->content_length;
	if (defined $expected && $length < $expected) {
		return $self->_failed("incomplete download ($length of $expected bytes)");
	}

	my ($data, $error);

	if ($state->{next} < 0) {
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

	push @{ $state->{queue} }, $data;

	$state->{next}++;
	$state->{tries} = 0;
	$state->{fetching} = 0;

	$self->_fill;
}

sub _failed {
	my ($self, $error, $final) = @_;
	my $state = ${*$self}{dash};

	return if $state->{closed};

	delete $state->{http};

	my $what = $state->{next} < 0 ? 'init segment' : "segment $state->{next}";

	if (!$final && ++$state->{tries} <= RETRIES) {
		$log->warn("DASH $what failed ($error), retrying");
		Slim::Utils::Timers::setTimer($self, Time::HiRes::time() + RETRY_DELAY, \&_fetch);
		return;
	}

	$log->error("DASH stream failed at $what: $error");

	$state->{fetching} = 0;
	$state->{error} = $state->{done} = 1;
}

1;
