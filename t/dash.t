#!/usr/bin/perl

# Tests for Slim::Utils::DASH and Slim::Player::Protocols::DASH.
# Run from the server directory: perl t/dash.t
# No network: the HTTP client is replaced by a stub serving t/dashflac/.

use strict;
use warnings;

use FindBin qw($Bin);
use Test::More;

BEGIN { chdir "$Bin/.." or die "chdir: $!" }
use lib '.';
# bundled modules (XML::Simple) last, so the system Test::More is used
BEGIN { push @INC, 'CPAN' }

# --- stubs for the server modules the stream handler uses ---

my (%files, @requests, %fail, @timers);

BEGIN {
	no strict 'refs';

	*{'main::INFOLOG'}  = sub () { 0 };
	*{'main::DEBUGLOG'} = sub () { 0 };
	*{'main::ISWINDOWS'} = sub () { 0 };

	$INC{'Slim/Utils/Log.pm'} = 1;
	package Slim::Utils::Log;
	sub import { no strict 'refs'; *{caller() . '::logger'} = sub { bless {}, 'Slim::Utils::Log' } }
	sub AUTOLOAD { 0 }

	$INC{'Slim/Utils/Timers.pm'} = 1;
	package Slim::Utils::Timers;
	sub setTimer { my ($obj, $when, $cb) = @_; push @timers, [ $obj, $cb ] }
	sub killTimers { @timers = () }

	$INC{'Slim/Networking/SimpleAsyncHTTP.pm'} = 1;
	package Slim::Networking::SimpleAsyncHTTP;
	sub new { my ($class, $cb, $ecb) = @_; bless { cb => $cb, ecb => $ecb }, $class }
	sub get {
		my ($self, $url) = @_;
		push @requests, $url;
		if ($fail{$url} && $fail{$url}-- > 0) {
			return $self->{ecb}->($self, '503 Service Unavailable');
		}
		my $data = $files{$url};
		return $self->{ecb}->($self, '404 Not Found') unless defined $data;
		$self->{content} = $data;
		$self->{cb}->($self);
	}
	sub content { $_[0]->{content} }
	sub contentRef { \$_[0]->{content} }

	# segments use Async::HTTP. Each connection is a real socketpair, so the
	# handler can test it like a network socket; the request reuses an open
	# one, like Async::HTTP does. %short: hand back a truncated body once (a
	# stalled download). $hold: keep the next request pending, to test close.
	# %drop: the server closes the idle connection after this URL. %stale:
	# the next request on a reused connection fails before any response.
	$INC{'Slim/Networking/Async/HTTP.pm'} = 1;
	package Slim::Networking::Async::HTTP;
	use IO::Socket;
	our (%short, $hold, @pending, $disconnects, $connections, %drop, %stale);
	sub new { bless {}, shift }
	sub socket { $_[0]->{socket} }
	sub request { $_[0]->{request} }
	sub response { $_[0]->{response} }
	sub disconnect {
		my $self = shift;
		return unless $self->{socket};
		close $self->{socket};
		close $self->{peer};
		$self->{socket} = $self->{peer} = undef;
		$disconnects++;
	}
	sub send_request {
		my ($self, $args) = @_;
		my $url = $args->{request}->uri->as_string;
		push @requests, $url;
		$self->{request} = $args->{request};
		$self->{response} = undef;
		if ($self->{socket}) {
			if ($stale{$url} && $stale{$url}-- > 0) {
				$self->disconnect;
				return $args->{onError}->($self, 'Error reading headers: Server closed connection without sending any data back');
			}
		}
		else {
			@$self{qw(socket peer)} = IO::Socket->socketpair(AF_UNIX, SOCK_STREAM, PF_UNSPEC) or die "socketpair: $!";
			bless $self->{socket}, 'StubSocket';
			$connections++;
		}
		if ($hold) { $hold = 0; push @pending, [ $self, $args ]; return }
		# a status error comes with its response, like in Async::HTTP
		if ($fail{$url} && $fail{$url}-- > 0) {
			$self->{response} = bless { code => 503 }, 'StubResponse';
			$self->disconnect;
			return $args->{onError}->($self, '503 Service Unavailable');
		}
		my $data = $files{$url};
		if (!defined $data) {
			$self->{response} = bless { code => 404 }, 'StubResponse';
			$self->disconnect;
			return $args->{onError}->($self, '404 Not Found');
		}
		my $length = length $data;
		# a stalled download times out, which closes the connection
		if ($short{$url} && $short{$url}-- > 0) {
			$data = substr($data, 0, $length / 2);
			$self->disconnect;
		}
		# like Async::HTTP: stop reading once readLimit bytes are in, and close
		if ($args->{readLimit} && length $data > $args->{readLimit}) {
			$data = substr($data, 0, $args->{readLimit});
			$self->disconnect;
		}
		close $self->{peer} if $self->{peer} && $drop{$url} && $drop{$url}-- > 0;
		$self->{response} = bless { content => $data, length => $length }, 'StubResponse';
		$args->{onBody}->($self);
	}

	# Net::HTTP's read buffer is empty between responses
	package StubSocket;
	our @ISA = ('IO::Socket');
	sub _rbuf_length { 0 }

	package StubResponse;
	sub content_ref { \$_[0]->{content} }
	sub headers { $_[0] }
	sub content_length { $_[0]->{length} }

	package Song;
	sub new { bless { seek => $_[1] }, $_[0] }
	sub seekdata { $_[0]->{seek} }
	sub startOffset { $_[0]->{startOffset} = $_[1] if @_ > 1; $_[0]->{startOffset} }
	sub duration { $_[0]->{duration} = $_[1] if @_ > 1; $_[0]->{duration} }
}

use Slim::Utils::DASH;
use Slim::Player::Protocols::DASH;
use Slim::Utils::Errno;

my $dir = 't/dashflac';
my $base = 'https://cdn.example/x/';

sub slurp { my $f = shift; open my $h, '<:raw', $f or die "$f: $!"; local $/; <$h> }

my $mpd = slurp("$dir/stream.mpd");
%files = map { ("$base$_" => slurp("$dir/$_")) } qw(stream.mpd init.mp4 seg-1.m4s seg-2.m4s seg-3.m4s);

my @frames = map { scalar Slim::Utils::DASH::flacFrames(slurp("$dir/seg-$_.m4s")) } 1 .. 3;
my ($header, $info) = Slim::Utils::DASH::flacHeader(slurp("$dir/init.mp4"));
my ($partialHeader) = Slim::Utils::DASH::flacHeader(slurp("$dir/init.mp4"), 1);

# --- fMP4 ---

like($header, qr/\AfLaC\x80\x00\x00\x22/s, 'header is fLaC and a last STREAMINFO block');
is_deeply($info, { samplerate => 48000, channels => 1, samplesize => 16, total_samples => 0, timescale => 48000 }, 'STREAMINFO values and timescale');
is(length $partialHeader, length $header, 'a partial header has the same blocks');
is(substr($partialHeader, 8 + 18, 16), "\0" x 16, 'a partial header has no MD5');
is(substr($partialHeader, 0, 8 + 13), substr($header, 0, 8 + 13), '... and keeps rate, channels and sample size');
is(length join('', @frames), 39300, 'frames have the length of the ffmpeg remux');
is(join('', @frames), audio_of(slurp("$dir/ref.flac")), 'frames match the ffmpeg -c copy reference');

my ($none, $err) = Slim::Utils::DASH::flacFrames('garbage!');
ok(!defined $none && $err, "garbage media segment is refused ($err)");
($none, $err) = Slim::Utils::DASH::flacHeader(slurp("$dir/seg-1.m4s"));
ok(!defined $none && $err, "media segment is not an init segment ($err)");

# --- seeking inside a segment ---

my $seg2 = slurp("$dir/seg-2.m4s");
my $samples = Slim::Utils::DASH::_samples(\$seg2);
is(scalar @$samples, 11, 'the sample table has an entry per FLAC frame');
sub firstBytes { my $n = shift; my $b = 0; $b += $samples->[$_]->[0] for 0 .. $n - 1; $b }

my $ts = $info->{timescale};
my ($kept, $skipped) = Slim::Utils::DASH::skipFrames(\$seg2, $frames[1], 0, $ts);
ok($kept eq $frames[1] && !$skipped, 'nothing is dropped at the segment start');
($kept, $skipped) = Slim::Utils::DASH::skipFrames(\$seg2, $frames[1], 0.528, $ts);
is($kept, substr($frames[1], firstBytes(5)), 'frames that end before the position are dropped');
is(sprintf('%.3f', $skipped), '0.480', '... and the dropped seconds are returned');
($kept, $skipped) = Slim::Utils::DASH::skipFrames(\$seg2, $frames[1], 0.9601, $ts);
is($kept, substr($frames[1], firstBytes(10)), 'frames ending just before the position are dropped');
($kept, $skipped) = Slim::Utils::DASH::skipFrames(\$seg2, $frames[1], 1.05, $ts);
is($kept, substr($frames[1], firstBytes(10)), 'the frame holding the position is kept');
($kept, $skipped) = Slim::Utils::DASH::skipFrames(\$seg2, $frames[1], 2, $ts);
ok($kept eq $frames[1] && !$skipped, 'a position past the audio keeps all frames rather than none');
($kept, $skipped) = Slim::Utils::DASH::skipFrames(\$seg2, $frames[1], 0.5, 0);
ok($kept eq $frames[1] && !$skipped, 'nothing is dropped without a timescale');
($kept, $skipped) = Slim::Utils::DASH::skipFrames(\$seg2, $frames[1] . 'x', 0.5, $ts);
ok($kept eq $frames[1] . 'x' && !$skipped, 'nothing is dropped if the sample table does not match the frames');
sub box { pack('Na4', 8 + length $_[1], $_[0]) . $_[1] }
sub moov { my $mdhd = shift; box('moov', box('trak', box('mdia', box('mdhd', $mdhd)))) }
my $v0 = moov(pack('NNNNN', 0, 1, 2, 96000, 1000));
my $v1 = moov(pack('N', 1 << 24) . pack('NNNN', 0, 1, 0, 2) . pack('NNN', 96000, 0, 1000));
is(Slim::Utils::DASH::_timescale(\$v0), 96000, 'timescale from a version 0 mdhd');
is(Slim::Utils::DASH::_timescale(\$v1), 96000, 'timescale from a version 1 mdhd');
my $short = moov(pack('NN', 0, 1));
ok(!defined Slim::Utils::DASH::_timescale(\$short), 'no timescale from a truncated mdhd');
my $init = slurp("$dir/init.mp4");
is(Slim::Utils::DASH::_timescale(\$init), 48000, 'timescale from the init segment');

my $garbage = 'garbage!';
($kept, $skipped) = Slim::Utils::DASH::skipFrames(\$garbage, $frames[1], 0.5, $ts);
ok($kept eq $frames[1] && !$skipped, 'nothing is dropped without a sample table');

# --- manifest ---

my $plan = Slim::Utils::DASH::parseManifest($mpd, "${base}stream.mpd?token=1");
is($plan->{init}, "${base}init.mp4", 'init URL is resolved against the manifest URL');
is_deeply([ map { $_->{url} } @{ $plan->{segments} } ], [ map { "${base}seg-$_.m4s" } 1 .. 3 ], 'segment URLs');
is_deeply([ map { $_->{start} } @{ $plan->{segments} } ], [ 0, 1.056, 2.112 ], 'segment start times');
is($plan->{duration}, 3, 'duration');
is($plan->{bandwidth}, 128000, 'bandwidth');

is(Slim::Utils::DASH::segmentForTime($plan, 0), 0, 'time 0 is the first segment');
is(Slim::Utils::DASH::segmentForTime($plan, 1.056), 1, 'a boundary starts the next segment');
is(Slim::Utils::DASH::segmentForTime($plan, 1.2), 1, 'time inside the second segment');
is(Slim::Utils::DASH::segmentForTime($plan, 30), 3, 'time past the end');

sub manifest {
	my ($body, %attr) = @_;
	my $type = $attr{type} || 'static';
	my $set = $attr{set} || '';
	return qq{<?xml version="1.0"?><MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="$type" mediaPresentationDuration="PT10S">}
		. qq{<Period><AdaptationSet $set>$body</AdaptationSet></Period></MPD>};
}

sub parses {
	my ($xml, $url) = @_;
	my ($p, $e) = Slim::Utils::DASH::parseManifest($xml, $url || 'https://h/a/m.mpd');
	return $p || $e;
}

my $tmpl = '<SegmentTemplate timescale="1000" initialization="$RepresentationID$/init.mp4" media="$RepresentationID$/$Number%03d$.m4s" duration="4000" startNumber="0"/>';

my $p = parses(manifest(qq{<Representation id="hi" codecs="flac" bandwidth="2000">$tmpl</Representation>}));
is($p->{init}, 'https://h/a/hi/init.mp4', '$RepresentationID$ in the init template');
is_deeply([ map { $_->{url} } @{ $p->{segments} } ], [ map { "https://h/a/hi/$_.m4s" } qw(000 001 002) ], '@duration gives ceil(10/4) segments with %03d');

$p = parses(manifest(
	qq{<Representation id="lo" codecs="flac" bandwidth="1000">$tmpl</Representation>}
	. qq{<Representation id="hi" codecs="flac" bandwidth="2000">$tmpl</Representation>}
	. qq{<Representation id="aac" codecs="mp4a.40.2" bandwidth="9000">$tmpl</Representation>}
));
is($p->{bandwidth}, 2000, 'the FLAC representation with the highest bandwidth is used');

$p = parses(manifest(
	qq{<Representation id="drm" codecs="flac" bandwidth="9000"><ContentProtection schemeIdUri="x"/>$tmpl</Representation>}
	. qq{<Representation id="clear" codecs="flac" bandwidth="1000">$tmpl</Representation>}
));
is($p->{bandwidth}, 1000, 'a protected representation is skipped');

like(parses(manifest(qq{<Representation id="drm" codecs="flac"><ContentProtection schemeIdUri="x"/>$tmpl</Representation>})),
	qr/no unprotected FLAC/, 'only a protected FLAC representation is refused');
like(parses(manifest(qq{<Representation id="a" codecs="flac">$tmpl</Representation>}, type => 'dynamic')),
	qr/live/, 'live manifests are refused');
like(parses(manifest(qq{<Representation id="a" codecs="flac"><SegmentBase indexRange="0-99"/></Representation>})),
	qr/byte-range/, 'SegmentBase is refused');
like(parses(qq{<?xml version="1.0"?><!DOCTYPE x [<!ENTITY e SYSTEM "file:///etc/passwd">]><MPD>&e;</MPD>}),
	qr/DTD/, 'a DTD is refused');
like(parses('/etc/passwd'), qr/not XML/, 'a file name is not read as a manifest');
is(ref parses("\xEF\xBB\xBF" . $mpd), 'HASH', 'a manifest with a UTF-8 BOM is read');
like(parses('<MPD><Period/><Period/></MPD>'), qr/more than one period/, 'several periods are refused');
like(parses(manifest(qq{<Representation id="a" codecs="flac">$tmpl</Representation>}), 'file:///tmp/m.mpd'),
	qr/http/, 'file: segment URLs are refused');

# timeline with an open repeat (r=-1) until the end of the period
$p = parses(manifest(qq{<Representation id="a" codecs="flac"><SegmentTemplate timescale="10" initialization="i" media="\$Time\$"><SegmentTimeline><S t="0" d="40" r="-1"/></SegmentTimeline></SegmentTemplate></Representation>}));
is_deeply([ map { $_->{url} } @{ $p->{segments} } ], [ map { "https://h/a/$_" } 0, 40, 80 ], 'r=-1 repeats until the end, $Time$');

# presentationTimeOffset shifts timeline times to the period start
$p = parses(manifest(qq{<Representation id="a" codecs="flac"><SegmentTemplate timescale="10" presentationTimeOffset="100" initialization="i" media="\$Time\$"><SegmentTimeline><S t="100" d="50" r="1"/></SegmentTimeline></SegmentTemplate></Representation>}));
is_deeply([ map { [ $_->{url}, $_->{start} ] } @{ $p->{segments} } ], [ [ 'https://h/a/100', 0 ], [ 'https://h/a/150', 5 ] ], 'presentationTimeOffset');

# an explicit timescale of 0 is refused, not replaced by the default
like(parses(manifest(qq{<Representation id="a" codecs="flac"><SegmentTemplate timescale="0" initialization="i" media="\$Number\$" duration="4"/></Representation>})),
	qr/invalid/, 'timescale="0" is refused (SegmentTemplate)');
like(parses(manifest(qq{<Representation id="a" codecs="flac"><SegmentList timescale="0" duration="5"><Initialization sourceURL="i.mp4"/><SegmentURL media="1.m4s"/></SegmentList></Representation>})),
	qr/invalid/, 'timescale="0" is refused (SegmentList)');

# a huge repeat count is refused before looping, without dying
like(parses(manifest(qq{<Representation id="a" codecs="flac"><SegmentTemplate timescale="10" initialization="i" media="\$Time\$"><SegmentTimeline><S t="0" d="40" r="99999999999999999999"/></SegmentTimeline></SegmentTemplate></Representation>})),
	qr/too many segments/, 'huge r is refused');
like(parses(manifest(qq{<Representation id="a" codecs="flac"><SegmentTemplate timescale="10" initialization="i" media="\$Time\$"><SegmentTimeline><S t="0" d="40" r="19999"/><S d="40"/></SegmentTimeline></SegmentTemplate></Representation>})),
	qr/too many segments/, 'repeats are counted across S elements');
my $huge = '9' x 400;
like(parses(manifest(qq{<Representation id="a" codecs="flac"><SegmentTemplate timescale="10" initialization="i" media="\$Time\$"><SegmentTimeline><S t="$huge" d="40" r="-1"/><S t="$huge" d="40"/></SegmentTimeline></SegmentTemplate></Representation>})),
	qr/too many segments/, 'huge timeline times are refused without dying');

# template on the AdaptationSet, BaseURL on several levels
$p = parses(qq{<MPD type="static" mediaPresentationDuration="PT8S"><BaseURL>https://cdn.other/root/</BaseURL><Period><AdaptationSet><BaseURL>set/</BaseURL>}
	. qq{<SegmentTemplate timescale="1" initialization="init" media="\$Number\$" duration="4"/><Representation id="a" codecs="flac"/></AdaptationSet></Period></MPD>});
is($p->{init}, 'https://cdn.other/root/set/init', 'BaseURL chain and inherited template');
is(scalar @{ $p->{segments} }, 2, 'inherited template duration');

$p = parses(manifest(qq{<Representation id="a" codecs="flac"><SegmentTemplate timescale="1" initialization="i" media="\$Number\$" duration="1" startNumber="1" endNumber="3"/></Representation>}));
is_deeply([ map { $_->{url} } @{ $p->{segments} } ], [ map { "https://h/a/$_" } 1 .. 3 ], 'endNumber limits the segments');

$p = parses(qq{<MPD type="static" mediaPresentationDuration="PT10S"><Period><SegmentTemplate timescale="1" initialization="t" media="t\$Number\$" duration="5"/><AdaptationSet>}
	. qq{<Representation id="a" codecs="flac"><SegmentList timescale="1" duration="5"><Initialization sourceURL="l.mp4"/><SegmentURL media="l1"/><SegmentURL media="l2"/></SegmentList></Representation></AdaptationSet></Period></MPD>});
is($p->{init}, 'https://h/a/l.mp4', 'a Representation SegmentList beats a Period SegmentTemplate');

# SegmentList
$p = parses(manifest(qq{<Representation id="a" codecs="flac"><SegmentList timescale="1" duration="5"><Initialization sourceURL="i.mp4"/><SegmentURL media="1.m4s"/><SegmentURL media="2.m4s"/></SegmentList></Representation>}));
is_deeply([ map { [ $_->{url}, $_->{start} ] } @{ $p->{segments} } ], [ [ 'https://h/a/1.m4s', 0 ], [ 'https://h/a/2.m4s', 5 ] ], 'SegmentList');
like(parses(manifest(qq{<Representation id="a" codecs="flac"><SegmentList duration="5"><Initialization sourceURL="i"/><SegmentURL media="1" mediaRange="0-9"/></SegmentList></Representation>})),
	qr/byte ranges/, 'SegmentList byte ranges are refused');

# --- stream handler ---

sub play {
	my (%args) = @_;
	my $song = Song->new($args{seek} ? { timeOffset => $args{seek} } : undef);
	@requests = ();

	my $sock = Slim::Player::Protocols::DASH->new({ song => $song, %args });
	return (undef, $song) unless $sock;

	my ($out, $eintr, $ended, $failed) = ('', 0, 0, 0);
	for (1 .. 1000) {
		my $n = $sock->sysread(my $buf, 5000);
		if (!defined $n) {
			$eintr++;
			if ($! == -1) { $failed = 1; last }
			die "unexpected error $!" unless $! == EINTR;
			# let a retry timer fire
			my $t = shift @timers;
			$t->[1]->($t->[0]) if $t;
			next;
		}
		if ($n == 0) { $ended = 1; last }
		$out .= $buf;
	}

	return ($out, $song, $sock, $ended, $failed);
}

sub connections { $Slim::Networking::Async::HTTP::connections = $Slim::Networking::Async::HTTP::disconnects = 0 }

connections();
my ($out, $song, $stream) = play(manifest => $mpd, manifestUrl => "${base}stream.mpd");
is($out, $header . join('', @frames), 'stream is the FLAC header and all frames');
ok($song->duration > 0, 'song duration is taken from the manifest');
is_deeply(\@requests, [ map { "$base$_" } qw(init.mp4 seg-1.m4s seg-2.m4s seg-3.m4s) ], 'segments are fetched in order, once');
is($Slim::Networking::Async::HTTP::connections, 1, 'all segments are fetched on one connection');
is($Slim::Networking::Async::HTTP::disconnects, 0, '... which stays open while the stream is');
undef $stream;
is($Slim::Networking::Async::HTTP::disconnects, 1, '... and is closed with the stream');
ok(!$song->startOffset, 'no start offset without seeking');

{
	connections();
	local $Slim::Networking::Async::HTTP::drop{"${base}seg-1.m4s"} = 1;
	($out) = play(manifest => $mpd, manifestUrl => "${base}stream.mpd");
	is($out, $header . join('', @frames), 'a connection the server closed while idle is not reused');
	is($Slim::Networking::Async::HTTP::connections, 2, '... the next segment opens a new one');
	is(scalar @requests, 4, '... without a failed request');
}
{
	connections();
	my $sock = Slim::Player::Protocols::DASH->new({ song => Song->new, manifest => $mpd, manifestUrl => "${base}stream.mpd" });
	# a long pause in playback: the connection was idle for too long
	${*$sock}{dash}->{lastUse} -= Slim::Player::Protocols::DASH::MAX_IDLE() + 1;
	my $data = '';
	while (my $n = $sock->sysread(my $buf, 1 << 20)) { $data .= $buf }
	is($data, $header . join('', @frames), 'a connection idle for too long is not reused');
	is($Slim::Networking::Async::HTTP::connections, 2, '... the next segment opens a new one');
	$sock->close;
	is($Slim::Networking::Async::HTTP::connections - $Slim::Networking::Async::HTTP::disconnects, 0, '... and none is left open');
}
{
	connections();
	local $Slim::Networking::Async::HTTP::stale{"${base}seg-2.m4s"} = 1;
	local $fail{"${base}seg-2.m4s"} = 2;
	($out) = play(manifest => $mpd, manifestUrl => "${base}stream.mpd");
	is($out, $header . join('', @frames), 'a reused connection that fails before any response is retried on a new one');
	is(scalar(grep { $_ eq "${base}seg-2.m4s" } @requests), 4, '... at once, and it does not count as a retry');
}
{
	connections();
	local $fail{"${base}seg-1.m4s"} = 1;
	($out) = play(manifest => $mpd, manifestUrl => "${base}stream.mpd");
	is($out, $header . join('', @frames), 'after a failed segment');
	is($Slim::Networking::Async::HTTP::connections, 2, '... the retry uses a new connection');
	is($Slim::Networking::Async::HTTP::connections - $Slim::Networking::Async::HTTP::disconnects, 0, '... and none is left open');
}
{
	my $http = Slim::Networking::Async::HTTP->new;
	$http->send_request({ request => HTTP::Request->new(GET => "${base}init.mp4"), onBody => sub {} });
	ok(Slim::Player::Protocols::DASH::_canReuse($http, "${base}seg-1.m4s"), 'an idle connection to the same server can be reused');
	ok(!Slim::Player::Protocols::DASH::_canReuse($http, 'https://other.example/x/seg-1.m4s'), '... not for another server');
	ok(!Slim::Player::Protocols::DASH::_canReuse($http, 'http://cdn.example/x/seg-1.m4s'), '... nor another scheme');
	close $http->{peer};
	ok(!Slim::Player::Protocols::DASH::_canReuse($http, "${base}seg-1.m4s"), '... nor once the server closed it');
	$http->disconnect;
	ok(!Slim::Player::Protocols::DASH::_canReuse($http, "${base}seg-1.m4s"), '... nor once it is closed');
}

($out, $song) = play(manifestUrl => "${base}stream.mpd");
is($out, $header . join('', @frames), 'the manifest can be loaded from its URL');

($out, $song) = play(manifest => $mpd, manifestUrl => "${base}stream.mpd", seek => 1.2);
is($out, $partialHeader . substr($frames[1], firstBytes(1)) . $frames[2], 'seeking starts at the frame holding the time');
is(sprintf('%.3f', $song->startOffset), '1.152', 'start offset is the start of that frame');
is_deeply(\@requests, [ map { "$base$_" } qw(init.mp4 seg-2.m4s seg-3.m4s) ], 'skipped segments are not downloaded');

my $seg1 = slurp("$dir/seg-1.m4s");
my $bytes = 0; $bytes += $_->[0] for @{ Slim::Utils::DASH::_samples(\$seg1) }[0 .. 4];
($out, $song) = play(manifest => $mpd, manifestUrl => "${base}stream.mpd", seek => 0.5);
is($out, $partialHeader . substr($frames[0], $bytes) . $frames[1] . $frames[2], 'seeking inside the first segment drops its first frames');
is(sprintf('%.3f', $song->startOffset), '0.480', '... and sets the start offset');

($out, $song) = play(manifest => $mpd, manifestUrl => "${base}stream.mpd", seek => 30);
is($out, $partialHeader, 'seeking past the end gives only the header');

%fail = ("${base}seg-2.m4s" => 1);
($out) = play(manifest => $mpd, manifestUrl => "${base}stream.mpd");
is($out, $header . join('', @frames), 'a failed segment download is retried');
is(scalar(grep { $_ eq "${base}seg-2.m4s" } @requests), 2, '... once');

%fail = ("${base}seg-2.m4s" => 10);
my ($ended, $midFailed);
($out, undef, undef, $ended, $midFailed) = play(manifest => $mpd, manifestUrl => "${base}stream.mpd");
is($out, $header . $frames[0], 'no audio after the retries are used up');
is(scalar(grep { $_ eq "${base}seg-2.m4s" } @requests), 1 + Slim::Player::Protocols::DASH::RETRIES(), '... after the first try and the retries');
ok($ended && !$midFailed, '... and the stream ends after what was buffered, without an error');
%fail = ();

%Slim::Networking::Async::HTTP::short = ("${base}seg-2.m4s" => 1);
($out, undef, undef, $ended) = play(manifest => $mpd, manifestUrl => "${base}stream.mpd");
is($out, $header . join('', @frames), 'a stalled (short) download is retried');
ok($ended, '... and the stream ends normally');

my $failed;
($out, undef, undef, $ended, $failed) = play(manifestUrl => "${base}missing.mpd");
ok($failed && $out eq '', 'a manifest URL that fails gives an error, so the song is marked as failed');

%fail = ("${base}seg-1.m4s" => 10);
($out, undef, undef, $ended, $failed) = play(manifest => $mpd, manifestUrl => "${base}stream.mpd");
ok($failed && $out eq '', 'if the first media segment fails, not even the header is read, and an error is returned');
%fail = ("${base}init.mp4" => 10);
($out, undef, undef, $ended, $failed) = play(manifest => $mpd, manifestUrl => "${base}stream.mpd");
ok($failed && $out eq '', '... the same if the init segment fails');
%fail = ();

my $max = Slim::Player::Protocols::DASH::MAX_SEGMENT();
my $limitPlan = { bandwidth => 8_000_000, segments => [ { duration => 4 }, { duration => 0 } ] };
is(Slim::Player::Protocols::DASH::_segmentLimit($limitPlan, 0), 4 * 4_000_000 + 1024 * 1024, 'segment limit is four times the expected size plus 1 MB');
is(Slim::Player::Protocols::DASH::_segmentLimit($limitPlan, -1), $max, 'the init segment gets the general limit');
is(Slim::Player::Protocols::DASH::_segmentLimit($limitPlan, 1), $max, '... as does a segment without a duration');
is(Slim::Player::Protocols::DASH::_segmentLimit({ bandwidth => 0, segments => [ { duration => 4 } ] }, 0), $max, '... or a manifest without a bandwidth');
is(Slim::Player::Protocols::DASH::_segmentLimit({ bandwidth => 100_000_000, segments => [ { duration => 30 } ] }, 0), $max, 'the limit never exceeds the general limit');
is(Slim::Player::Protocols::DASH::_segmentLimit({ bandwidth => $_, segments => [ { duration => 4 } ] }, 0), $max, "an invalid bandwidth ($_) gets the general limit") for '-2097154', '0.0', 'N/A';

my $tooSmall = length(slurp("$dir/seg-2.m4s")) - 1;
{
	no warnings 'redefine';
	my $orig = \&Slim::Player::Protocols::DASH::_segmentLimit;
	local *Slim::Player::Protocols::DASH::_segmentLimit = sub { $_[1] == 1 ? $tooSmall : $orig->(@_) };
	($out, undef, undef, $ended) = play(manifest => $mpd, manifestUrl => "${base}stream.mpd");
	is($out, $header . $frames[0], 'a segment over its limit is refused without retries');
	ok($ended, '... and the stream ends');
	is(scalar(grep { $_ eq "${base}seg-2.m4s" } @requests), 1, '... after a single request');
}
{
	no warnings 'redefine';
	my $orig = \&Slim::Player::Protocols::DASH::_segmentLimit;
	local *Slim::Player::Protocols::DASH::_segmentLimit = sub { $_[1] == 1 ? $tooSmall + 1 : $orig->(@_) };
	($out) = play(manifest => $mpd, manifestUrl => "${base}stream.mpd");
	is($out, $header . join('', @frames), 'a segment of exactly its limit is accepted');
}

is(Slim::Player::Protocols::DASH->getSeekDataByPosition, undef, 'no byte-position seek data, so reconnects seek by time');

{
	@requests = ();
	$Slim::Networking::Async::HTTP::hold = 1;
	$Slim::Networking::Async::HTTP::disconnects = 0;
	my $sock = Slim::Player::Protocols::DASH->new({ song => Song->new, manifest => $mpd, manifestUrl => "${base}stream.mpd" });
	is(scalar @Slim::Networking::Async::HTTP::pending, 1, 'init segment request is in flight');
	$sock->close;
	is($Slim::Networking::Async::HTTP::disconnects, 1, 'close aborts the in-flight download');
	my ($http, $args) = @{ shift @Slim::Networking::Async::HTTP::pending };
	$args->{onError}->($http, 'aborted');
	is(scalar @timers, 0, 'a late callback after close does nothing');
	is($sock->sysread(my $buf, 100), 0, 'a closed stream is at its end');
}

my ($sock) = (play(manifest => '<MPD type="dynamic"><Period/></MPD>', manifestUrl => $base))[2];
ok(!$sock, 'a manifest that cannot be played gives no stream');

done_testing;

# FLAC frames of a .flac file: skip "fLaC" and the metadata blocks
sub audio_of {
	my $data = shift;
	my $pos = 4;
	while (1) {
		my $head = unpack('N', substr($data, $pos, 4));
		$pos += 4 + ($head & 0xffffff);
		last if $head & 0x80000000;
	}
	return substr($data, $pos);
}
