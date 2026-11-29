use strict;
use warnings;

use FindBin qw($Bin);
use File::Spec;
use IO::Socket::INET;
use POSIX qw(_exit);
use Test::More;

BEGIN { chdir "$Bin/.." or die "chdir: $!" }

use lib '.';
use Slim::Formats::DashFlac;

my $dir = 't/dashflac';
my $manifest = "$dir/stream.mpd";

my $reference = flac_audio(read_bytes("$dir/ref.flac"));
my $all_frames = mdat_audio("$dir/seg-1.m4s") . mdat_audio("$dir/seg-2.m4s") . mdat_audio("$dir/seg-3.m4s");
is(length $all_frames, 39300, 'fixture frames are the ffmpeg remux length');
is($all_frames, $reference, 'concatenated mdat payloads match ffmpeg -c copy frames');

my $full = capture($manifest);
is(flac_audio($full), $reference, 'local manifest remuxes to the reference FLAC frames');
like($full, qr/\AfLaC\x80\x00\x00\x22/, 'output starts with a last STREAMINFO block');

my $boundary = 50688 / 48000;
my $from_boundary = capture($manifest, $boundary);
is(flac_audio($from_boundary), mdat_audio("$dir/seg-2.m4s") . mdat_audio("$dir/seg-3.m4s"),
	'seeking to the first segment boundary drops that segment');

my $from_middle = capture($manifest, 1.2);
is(flac_audio($from_middle), mdat_audio("$dir/seg-2.m4s") . mdat_audio("$dir/seg-3.m4s"),
	'seeking into the second segment drops the first');

my $from_start = capture($manifest, 0);
is(flac_audio($from_start), $reference, 'a zero start keeps every segment');

my $past_end = capture($manifest, 30);
is(flac_audio($past_end), '', 'seeking past the end yields a header and no frames');
like($past_end, qr/\AfLaC/, 'seeking past the end still writes a FLAC header');

my $file_url = 'file://' . File::Spec->rel2abs($manifest);
is(flac_audio(capture($file_url)), $reference, 'a file URL manifest remuxes the same way');

{
	my $spaced = "$dir/a b.mpd";
	open my $spaced_fh, '>:raw', $spaced or die $!;
	print $spaced_fh read_bytes($manifest);
	close $spaced_fh;
	my $spaced_url = 'file://' . File::Spec->rel2abs($spaced);
	$spaced_url =~ s/ /%20/g;
	my $spaced_audio = eval { flac_audio(capture($spaced_url)) };
	my $spaced_err = $@;
	unlink $spaced;
	is($spaced_audio, $reference, 'a file URL decodes percent-encoded characters');
	diag($spaced_err) if $spaced_err;
}

my $script_full = script($manifest);
is($?, 0, 'dash-flac exits 0');
is(flac_audio($script_full), $reference, 'Bin/dash-flac remuxes the fixture');

my $script_seek = script($manifest, '1.2');
is(flac_audio($script_seek), mdat_audio("$dir/seg-2.m4s") . mdat_audio("$dir/seg-3.m4s"),
	'Bin/dash-flac honors the start offset');

my $missing = script('/no/such/manifest.mpd');
is($? >> 8, 1, 'a missing manifest exits 1');
like($missing, qr/\Adash-flac: cannot read DASH data\n\z/, 'missing manifest error has no path');

my $usage = script();
is($? >> 8, 1, 'usage exits 1');
like($usage, qr/usage: dash-flac/, 'usage text is printed');

my ($port, $pid) = start_server($dir);
END {
	if ($pid) {
		kill 'TERM', $pid;
		waitpid $pid, 0;
	}
}

my $http_manifest = "http://127.0.0.1:$port/stream.mpd";
is(flac_audio(capture($http_manifest)), $reference, 'HTTP manifest and segments remux');

my $redirected = "http://127.0.0.1:$port/go/short";
is(flac_audio(capture($redirected)), $reference, 'a redirected manifest resolves segments against the final URL');

my $secret = "http://127.0.0.1:$port/missing?token=supersecret";
my $leaked = eval { capture($secret); 1 } ? '' : $@;
like($leaked, qr/DASH download failed \(404\)/, 'HTTP 404 is reported by status');
unlike($leaked, qr/supersecret|token=/, 'download errors do not include the URL');

my $outside = eval {
	capture_xml(mpd(init => '../outside.mp4', media => 'seg-$Number$.m4s'), $manifest);
	1;
};
ok(!$outside, 'a segment outside the manifest directory is rejected');
like($@, qr/outside the manifest/, 'outside-segment error does not include a path');

my $symlink = "$dir/escape-link";
my $marker = File::Spec->rel2abs('t/dashflac-secret-marker');
open my $marker_fh, '>', $marker or die $!;
print $marker_fh "secret-marker\n";
close $marker_fh;
symlink $marker, $symlink or die $!;
my $escaped = eval {
	capture_xml(mpd(init => 'escape-link', media => 'seg-$Number$.m4s'), $manifest);
	1;
};
ok(!$escaped, 'a symlink segment that leaves the manifest directory is rejected');
like($@, qr/outside the manifest/, 'symlink escape is rejected before it is read');
unlink $symlink, $marker;

{
	open my $sink, '>:raw', \my $buf;
	my $calls = 0;
	my $ok = eval {
		Slim::Formats::DashFlac::stream_to(
			\scalar_mpd(init => 'file:///tmp/local-secret', media => 'seg-$Number$.m4s'),
			undef,
			$sink,
			base  => 'http://cdn.example/track.mpd',
			fetch => sub { $calls++; return 'x' },
		);
		1;
	};
	ok(!$ok, 'a remote manifest cannot name a file URL');
	like($@, qr/not supported/, 'remote file URL is rejected');
	is($calls, 0, 'rejected remote file URL is not fetched');
}

my @seen;
my $rich = scalar_mpd(
	extra_rep => 1,
	init      => '$$-$RepresentationID$-$Bandwidth$-init.mp4',
	media     => 'seg-$Number%03d$-$Time$.m4s?a=1&amp;b=2',
	base_url  => 'http://cdn.example/audio/',
	timeline  => '<S t="0" d="48000" r="1"/>',
	timescale => 48000,
	bandwidth => 900000,
	rep_id    => 'hi',
);
open my $rich_out, '>:raw', \my $rich_buf;
Slim::Formats::DashFlac::stream_to(\$rich, 1.2, $rich_out, fetch => sub {
	my $url = shift;
	push @seen, $url;
	return $url =~ /init/ ? synthetic_init() : synthetic_segment($url);
});
is_deeply(\@seen, [
	'http://cdn.example/audio/$-hi-900000-init.mp4',
	'http://cdn.example/audio/seg-002-48000.m4s?a=1&b=2',
], 'template, BaseURL, bandwidth and seek select one remote representation');
is(flac_audio($rich_buf), synthetic_frame('seg-002-48000.m4s'), 'seek keeps the addressed synthetic frame');

@seen = ();
open my $inherit_out, '>:raw', \my $inherit_buf;
my $inherit = <<'XML';
<MPD type="static" mediaPresentationDuration="PT2.0S">
  <Period>
    <AdaptationSet>
      <SegmentTemplate timescale="10" initialization="init.mp4" media="parent-$Number$.m4s" startNumber="1">
        <SegmentTimeline><S t="0" d="10" r="1"/></SegmentTimeline>
      </SegmentTemplate>
      <Representation id="a" bandwidth="5" codecs="flac" mimeType="audio/mp4">
        <SegmentTemplate media="child-$Number$.m4s"/>
      </Representation>
    </AdaptationSet>
  </Period>
</MPD>
XML
Slim::Formats::DashFlac::stream_to(\$inherit, undef, $inherit_out,
	base => 'http://cdn.example/audio/',
	fetch => sub {
		my $url = shift;
		push @seen, $url;
		return $url =~ /init/ ? synthetic_init() : synthetic_segment($url);
	},
);
is_deeply(\@seen, [
	'http://cdn.example/audio/init.mp4',
	'http://cdn.example/audio/child-1.m4s',
	'http://cdn.example/audio/child-2.m4s',
], 'a representation inherits the adaptation-set timeline and overrides the media name');

@seen = ();
open my $list_out, '>:raw', \my $list_buf;
my $list = <<'XML';
<MPD type="static" mediaPresentationDuration="PT2.0S">
  <Period>
    <AdaptationSet>
      <Representation id="a" bandwidth="5" codecs="flac" mimeType="audio/mp4">
        <SegmentList timescale="10" duration="10" startNumber="1">
          <Initialization sourceURL="init.mp4"/>
          <SegmentURL media="a.m4s"/>
          <SegmentURL media="b.m4s"/>
        </SegmentList>
      </Representation>
    </AdaptationSet>
  </Period>
</MPD>
XML
Slim::Formats::DashFlac::stream_to(\$list, undef, $list_out,
	base => 'http://cdn.example/audio/',
	fetch => sub {
		my $url = shift;
		push @seen, $url;
		return $url =~ /init/ ? synthetic_init() : synthetic_segment($url);
	},
);
is_deeply(\@seen, [
	'http://cdn.example/audio/init.mp4',
	'http://cdn.example/audio/a.m4s',
	'http://cdn.example/audio/b.m4s',
], 'SegmentList initialization and media URLs are played in order');
is(flac_audio($list_buf), synthetic_frame('a.m4s') . synthetic_frame('b.m4s'),
	'64-bit and size-zero mdat payloads are concatenated');

rejects('DASH manifest is not a static stream', scalar_mpd(type => 'dynamic'));
rejects('DASH manifest is protected', scalar_mpd(protect => 1));
rejects('DASH manifest has no FLAC stream', scalar_mpd(codecs => 'mp4a.40.2'));
rejects('DASH manifest has more than one FLAC period', scalar_mpd(two_periods => 1));
rejects('DASH byte ranges are not supported', scalar_mpd(index_range => '0-99'));
rejects('DASH start time is not a number', scalar_mpd(), 'nope');
rejects('DASH segment template is not supported', scalar_mpd(media => 'seg-$Foo$.m4s'));

my $clear_calls = 0;
open my $clear_out, '>:raw', \my $clear_buf;
my $ok_clear = eval {
	Slim::Formats::DashFlac::stream_to(\scalar_mpd(protect_low => 1), undef, $clear_out,
		base => 'http://cdn.example/audio/',
		fetch => sub {
		my $url = shift;
		$clear_calls++;
		die "fetched protected url: $url\n" if $url =~ /protected/;
		return $url =~ /init/ ? synthetic_init() : synthetic_segment($url);
	});
	1;
};
ok($ok_clear, 'an unprotected FLAC representation is playable beside a protected one') or diag($@);
ok($clear_calls, 'the clear representation is fetched');

my $convert = read_bytes('convert.conf');
like($convert, qr/^mpd flc \* \*\n\t# (R:\{PATH=%F\}F:\{PATH=%f\}T:\{START=%s\})\n\t\[dash-flac\] \$PATH\$ \$START\$/m,
	'convert.conf publishes the mpd to flac rule');
my ($caps) = $convert =~ /^mpd flc \* \*\n\t# (\S.*)\n/m;
like($caps, qr/\A([A-Z](:\{\w+=[^}]+\})?)+\z/, 'mpd rule capabilities match the server parser');
like(read_bytes('types.conf'), qr/^mpd\s+mpd\s+application\/dash\+xml\s+audio\s*$/m,
	'types.conf registers the mpd suffix');
my $helper = read_bytes('Slim/Player/TranscodingHelper.pm');
ok(index($helper, q{$name eq 'dash-flac'}) >= 0, 'dash-flac runs under this Perl');
ok(index($helper, q{--insecure}) >= 0, 'dash-flac honors insecureHTTPS');
ok(index($helper, 'catfile($Bin') < 0, 'the script path is not taken from FindBin');
my $misc = read_bytes('Slim/Utils/Misc.pm');
ok(index($misc, q{$executable ne 'dash-flac'}) >= 0, 'Windows findbin does not rename dash-flac to an exe');

my @edge;
my $fetch_edge = sub {
	my $url = shift;
	push @edge, $url;
	return $url =~ /init/ ? synthetic_init() : synthetic_segment($url);
};

@edge = ();
open my $host_out, '>:raw', \my $host_buf;
Slim::Formats::DashFlac::stream_to(
	\scalar_mpd(timeline => '<S t="0" d="10"/>', timescale => 10),
	undef, $host_out, base => 'https://cdn.example.com', fetch => $fetch_edge,
);
is($edge[0], 'https://cdn.example.com/init.mp4', 'a host-only base keeps its host');

@edge = ();
open my $proto_out, '>:raw', \my $proto_buf;
Slim::Formats::DashFlac::stream_to(
	\scalar_mpd(init => '//cdn2.example/init.mp4', media => '//cdn2.example/s$Number$.m4s',
		timeline => '<S t="0" d="10"/>', timescale => 10),
	undef, $proto_out, base => 'https://cdn.example/audio/track.mpd', fetch => $fetch_edge,
);
is($edge[0], 'https://cdn2.example/init.mp4', 'a protocol-relative URL keeps the manifest scheme');
is($edge[1], 'https://cdn2.example/s1.m4s', 'a protocol-relative media URL is not appended to the old host');

@edge = ();
open my $slash_out, '>:raw', \my $slash_buf;
Slim::Formats::DashFlac::stream_to(
	\scalar_mpd(timeline => '<S t="0" d="10"/>', timescale => 10),
	undef, $slash_out, base => 'http://cdn.example/signed//file.mpd', fetch => $fetch_edge,
);
is($edge[0], 'http://cdn.example/signed//init.mp4', 'an empty path segment is preserved');

@edge = ();
open my $ident_out, '>:raw', \my $ident_buf;
Slim::Formats::DashFlac::stream_to(
	\scalar_mpd(media => 'x-$RepresentationID$$Number$.m4s', rep_id => 'hi',
		timeline => '<S t="0" d="10"/>', timescale => 10),
	undef, $ident_out, base => 'http://cdn.example/audio/', fetch => $fetch_edge,
);
is($edge[1], 'http://cdn.example/audio/x-hi1.m4s', 'adjacent template identifiers are both substituted');

@edge = ();
open my $dollar_out, '>:raw', \my $dollar_buf;
Slim::Formats::DashFlac::stream_to(
	\scalar_mpd(media => '$$Name-$Number$.m4s', timeline => '<S t="0" d="10"/>', timescale => 10),
	undef, $dollar_out, base => 'http://cdn.example/audio/', fetch => $fetch_edge,
);
is($edge[1], 'http://cdn.example/audio/$Name-1.m4s', '$$ is a literal dollar');

@edge = ();
open my $sig_out, '>:raw', \my $sig_buf;
my $signed = <<'XML';
<MPD type="static" mediaPresentationDuration="PT1.0S">
  <Period>
    <AdaptationSet>
      <Representation id="a" bandwidth="5" codecs="flac" mimeType="audio/mp4">
        <SegmentList timescale="10" duration="10" startNumber="1">
          <Initialization sourceURL="init.mp4?sig=$abc"/>
          <SegmentURL media="a.m4s?sig=$abc"/>
        </SegmentList>
      </Representation>
    </AdaptationSet>
  </Period>
</MPD>
XML
Slim::Formats::DashFlac::stream_to(\$signed, undef, $sig_out,
	base => 'http://cdn.example/audio/', fetch => $fetch_edge);
is_deeply(\@edge, [
	'http://cdn.example/audio/init.mp4?sig=$abc',
	'http://cdn.example/audio/a.m4s?sig=$abc',
], 'a SegmentList URL is not parsed as a template');

@edge = ();
open my $cdata_out, '>:raw', \my $cdata_buf;
my $cdata = <<'XML';
<MPD type="static" mediaPresentationDuration="PT1.0S">
  <Period>
    <BaseURL><![CDATA[http://cdn.example/audio/]]></BaseURL>
    <AdaptationSet>
      <Representation id="a" bandwidth="5" codecs="flac" mimeType="audio/mp4">
        <SegmentTemplate timescale="10" initialization="init.mp4" media="s$Number$.m4s" startNumber="1">
          <SegmentTimeline><S t="0" d="10"/></SegmentTimeline>
        </SegmentTemplate>
      </Representation>
    </AdaptationSet>
  </Period>
</MPD>
XML
Slim::Formats::DashFlac::stream_to(\$cdata, undef, $cdata_out, fetch => $fetch_edge);
is($edge[0], 'http://cdn.example/audio/init.mp4', 'a CDATA BaseURL is used');

@edge = ();
open my $gt_out, '>:raw', \my $gt_buf;
my $gt = <<'XML';
<MPD type="static" mediaPresentationDuration="PT1.0S">
  <Period>
    <AdaptationSet>
      <Representation id="a" bandwidth="5" codecs="flac" mimeType="audio/mp4">
        <SegmentTemplate note="a>b" timescale="10" initialization="init.mp4" media="s$Number$.m4s" startNumber="1">
          <SegmentTimeline><S t="0" d="10"/></SegmentTimeline>
        </SegmentTemplate>
      </Representation>
    </AdaptationSet>
  </Period>
</MPD>
XML
my $gt_ok = eval {
	Slim::Formats::DashFlac::stream_to(\$gt, undef, $gt_out,
		base => 'http://cdn.example/audio/', fetch => $fetch_edge);
	1;
};
ok($gt_ok, 'a quoted greater-than in an attribute does not split the tag') or diag($@);

@edge = ();
open my $pto_out, '>:raw', \my $pto_buf;
my $pto_duration = <<'XML';
<MPD type="static" mediaPresentationDuration="PT2.0S">
  <Period>
    <AdaptationSet>
      <Representation id="a" bandwidth="5" codecs="flac" mimeType="audio/mp4">
        <SegmentTemplate timescale="10" duration="10" startNumber="1" presentationTimeOffset="10"
          initialization="init.mp4" media="s$Number$.m4s"/>
      </Representation>
    </AdaptationSet>
  </Period>
</MPD>
XML
Slim::Formats::DashFlac::stream_to(\$pto_duration, undef, $pto_out,
	base => 'http://cdn.example/audio/', fetch => $fetch_edge);
is_deeply(\@edge, [
	'http://cdn.example/audio/init.mp4',
	'http://cdn.example/audio/s1.m4s',
	'http://cdn.example/audio/s2.m4s',
], 'presentationTimeOffset does not drop @duration segments');

@edge = ();
open my $pto_line_out, '>:raw', \my $pto_line_buf;
my $pto_line = <<'XML';
<MPD type="static" mediaPresentationDuration="PT2.0S">
  <Period>
    <AdaptationSet>
      <Representation id="a" bandwidth="5" codecs="flac" mimeType="audio/mp4">
        <SegmentTemplate timescale="10" presentationTimeOffset="10" initialization="init.mp4"
          media="s$Number$.m4s" startNumber="1">
          <SegmentTimeline><S t="0" d="10"/><S t="10" d="10"/></SegmentTimeline>
        </SegmentTemplate>
      </Representation>
    </AdaptationSet>
  </Period>
</MPD>
XML
Slim::Formats::DashFlac::stream_to(\$pto_line, undef, $pto_line_out,
	base => 'http://cdn.example/audio/', fetch => $fetch_edge);
is_deeply(\@edge, [
	'http://cdn.example/audio/init.mp4',
	'http://cdn.example/audio/s2.m4s',
], 'presentationTimeOffset skips timeline segments that end before the period');

my $checked = Slim::Formats::DashFlac::_http_client();
ok($checked->{verify_SSL}, 'HTTPS downloads check certificates');
my $open_http = Slim::Formats::DashFlac::_http_client(1);
ok(!$open_http->{verify_SSL}, 'the insecure flag turns certificate checks off');

done_testing();

sub capture {
	my ($source, $start) = @_;
	open my $fh, '>:raw', \my $buf;
	Slim::Formats::DashFlac::stream_to($source, $start, $fh);
	return $buf;
}

sub capture_xml {
	my ($xml, $base, $start) = @_;
	open my $fh, '>:raw', \my $buf;
	Slim::Formats::DashFlac::stream_to(\$xml, $start, $fh, base => $base);
	return $buf;
}

sub script {
	my @args = @_;
	my $err = "$dir/last-err.txt";
	my $pid = open my $fh, '-|';
	die "fork: $!" unless defined $pid;
	if ($pid == 0) {
		open STDERR, '>', $err or exit 127;
		exec $^X, 'Bin/dash-flac', @args;
		exit 127;
	}
	binmode $fh;
	local $/;
	my $out = <$fh>;
	close $fh;
	my $status = $?;
	my $errors = -f $err ? read_bytes($err) : '';
	unlink $err;
	$? = $status;
	return defined $out && length $out ? $out : $errors;
}

sub rejects {
	my ($message, $xml, $start) = @_;
	open my $fh, '>:raw', \my $buf;
	my $ok = eval {
		Slim::Formats::DashFlac::stream_to(\$xml, $start, $fh,
			base  => 'http://cdn.example/audio/',
			fetch => sub { die "fetch should not run\n" },
		);
		1;
	};
	ok(!$ok, $message);
	like($@, qr/\Q$message\E/, $message);
}

sub mpd {
	my %opt = @_;
	return scalar_mpd(%opt);
}

sub scalar_mpd {
	my %opt = @_;
	my $type = $opt{type} || 'static';
	my $codecs = $opt{codecs} || 'flac';
	my $init = $opt{init} || 'init.mp4';
	my $media = $opt{media} || 'seg-$Number$.m4s';
	my $timescale = $opt{timescale} || 48000;
	my $timeline = $opt{timeline} || '<S t="0" d="50688" r="1"/><S d="43776"/>';
	my $bandwidth = $opt{bandwidth} || 128000;
	my $rep_id = $opt{rep_id} || '0';
	my $base = $opt{base_url} ? "<BaseURL>$opt{base_url}</BaseURL>" : '';
	my $protect = $opt{protect} ? '<ContentProtection schemeIdUri="urn:mpeg:dash:mp4protection:2011"/>' : '';
	my $range = $opt{index_range} ? qq{ indexRange="$opt{index_range}"} : '';
	my $second = '';
	if ($opt{two_periods}) {
		$second = <<'XML';
  <Period>
    <AdaptationSet>
      <Representation id="other" bandwidth="1" codecs="flac" mimeType="audio/mp4">
        <SegmentTemplate timescale="1" initialization="init.mp4" media="seg-$Number$.m4s" startNumber="1" duration="1"/>
      </Representation>
    </AdaptationSet>
  </Period>
XML
	}
	my $low = '';
	if ($opt{extra_rep} || $opt{protect_low}) {
		my $low_protect = $opt{protect_low} ? '<ContentProtection schemeIdUri="urn:mpeg:dash:mp4protection:2011"/>' : '';
		$low = <<"XML";
      <Representation id="low" bandwidth="1" codecs="flac" mimeType="audio/mp4">
        $low_protect
        <SegmentTemplate timescale="$timescale" initialization="protected-init.mp4" media="protected-\$Number\$.m4s" startNumber="1" duration="48000"/>
      </Representation>
XML
	}

	return <<"XML";
<MPD type="$type" mediaPresentationDuration="PT3.0S">
  <Period>
    $base
    <AdaptationSet contentType="audio">
      $protect
      <Representation id="$rep_id" bandwidth="$bandwidth" codecs="$codecs" mimeType="audio/mp4">
        <SegmentTemplate timescale="$timescale" initialization="$init" media="$media" startNumber="1"$range>
          <SegmentTimeline>$timeline</SegmentTimeline>
        </SegmentTemplate>
      </Representation>
      $low
    </AdaptationSet>
  </Period>
  $second
</MPD>
XML
}

sub synthetic_init {
	my $streaminfo = "\x00" x 34;
	my $info = chr(0x00) . substr(pack('N', 34), 1) . $streaminfo;
	my $comment = chr(0x04) . substr(pack('N', 4), 1) . 'test';
	return box('dfLa', "\x00\x00\x00\x00" . $info . $comment);
}

sub synthetic_segment {
	my $url = shift;
	my ($name) = $url =~ m{/([^/?]+)(?:\?|\z)};
	$name = 'audio' unless defined $name;
	my $frame = synthetic_frame($name);
	my $half = int(length($frame) / 2);
	return box('moof', 'xxxx')
		. box64('mdat', substr($frame, 0, $half))
		. pack('N', 0) . 'mdat' . substr($frame, $half);
}

sub synthetic_frame {
	my $name = shift;
	return "\xff\xf8" . $name;
}

sub box {
	my ($type, $payload) = @_;
	return pack('N', 8 + length $payload) . $type . $payload;
}

sub box64 {
	my ($type, $payload) = @_;
	my $size = 16 + length $payload;
	return pack('N', 1) . $type . pack('NN', 0, $size) . $payload;
}

sub read_bytes {
	my $path = shift;
	open my $fh, '<:raw', $path or die "open $path: $!";
	local $/;
	return <$fh>;
}

sub flac_audio {
	my $flac = shift;
	return '' unless defined $flac && length $flac >= 4 && substr($flac, 0, 4) eq 'fLaC';
	my $off = 4;
	while ($off + 4 <= length $flac) {
		my $hdr = unpack('N', substr($flac, $off, 4));
		my $len = $hdr & 0xffffff;
		my $last = $hdr >> 31;
		$off += 4 + $len;
		last if $last;
	}
	return substr($flac, $off);
}

sub mdat_audio {
	my $path = shift;
	my $data = read_bytes($path);
	my $audio = '';
	my $off = 0;
	my $end = length $data;
	while ($off + 8 <= $end) {
		my $size = unpack('N', substr($data, $off, 4));
		my $type = substr($data, $off + 4, 4);
		my $header = 8;
		if ($size == 1) {
			my ($hi, $lo) = unpack('NN', substr($data, $off + 8, 8));
			$size = $lo;
			$header = 16;
		}
		elsif ($size == 0) {
			$size = $end - $off;
		}
		$audio .= substr($data, $off + $header, $size - $header) if $type eq 'mdat';
		$off += $size;
	}
	return $audio;
}

sub start_server {
	my $root = shift;
	my $server = IO::Socket::INET->new(
		LocalAddr => '127.0.0.1',
		LocalPort => 0,
		Listen    => 8,
		Reuse     => 1,
	) or die "listen: $!";
	my $port = $server->sockport;
	my $pid = fork();
	die "fork: $!" unless defined $pid;
	if ($pid == 0) {
		$SIG{TERM} = sub { _exit 0 };
		alarm 60;
		while (my $client = $server->accept) {
			alarm 60;
			binmode $client;
			my $buf = '';
			while ($buf !~ /\r\n\r\n/ && length $buf < 8192) {
				my $got = sysread($client, $buf, 4096, length $buf);
				last if !$got;
			}
			my ($path) = $buf =~ m{\AGET\s+(\S+)};
			$path = '/' unless defined $path;
			$path =~ s/\?.*//;
			if ($path eq '/go/short') {
				my $loc = "http://127.0.0.1:$port/cdn/a/stream.mpd";
				my $header = "HTTP/1.0 302 Found\r\nLocation: $loc\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
				syswrite($client, $header);
				close $client;
				next;
			}
			my $rel = $path;
			$rel =~ s{\A/}{};
			if ($rel =~ m{\Acdn/a/([A-Za-z0-9._-]+)\z}) {
				$rel = $1;
			}
			my $status = 200;
			my $body = '';
			if ($rel eq '' || $rel =~ m{(?:^|/)\.\.(?:/|$)} || $rel !~ m{\A[A-Za-z0-9._-]+\z}) {
				$status = 404;
			}
			else {
				my $file = "$root/$rel";
				if (open my $fh, '<:raw', $file) {
					local $/;
					$body = <$fh>;
				}
				else {
					$status = 404;
				}
			}
			my $reason = $status == 200 ? 'OK' : 'Not Found';
			my $header = "HTTP/1.0 $status $reason\r\nConnection: close\r\nContent-Length: " . length($body) . "\r\n\r\n";
			syswrite($client, $header);
			syswrite($client, $body) if length $body;
			close $client;
		}
		_exit 0;
	}
	close $server;
	return ($port, $pid);
}
