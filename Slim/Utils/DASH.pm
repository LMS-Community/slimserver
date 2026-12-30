package Slim::Utils::DASH;

# Lyrion Music Server Copyright 2026 Lyrion Community.
# This program is free software; you can redistribute it and/or
# modify it under the terms of the GNU General Public License,
# version 2.

=head1 NAME

Slim::Utils::DASH - read a static MPEG-DASH manifest with one FLAC representation

=head1 DESCRIPTION

Helpers used by L<Slim::Player::Protocols::DASH>. They do not do any I/O and
never die: every function returns its result, or C<undef> and an error string.

A FLAC DASH stream is an fMP4 initialization segment, whose C<dfLa> box holds
the FLAC metadata blocks, followed by media segments whose C<mdat> boxes hold
plain FLAC frames. "fLaC", the metadata blocks and the frames in order make a
normal FLAC stream.

Scope: static manifests, one period, one clear (unprotected) FLAC
representation, C<SegmentTemplate> or C<SegmentList> addressing. Live
manifests, byte ranges, DRM and bitrate switching are refused.

=cut

use strict;

use POSIX qw(ceil floor);
use URI;
use XML::Simple ();

use constant MAX_MANIFEST_SIZE => 2 * 1024 * 1024;
use constant MAX_SEGMENTS      => 20000;

=head2 parseManifest( $xml, $manifestUrl )

Returns a plan, or C<(undef, $error)>. C<$manifestUrl> is used to resolve
relative URLs and may be undef when the manifest only uses absolute URLs.

	{
		init     => 'https://...',
		segments => [ { url => 'https://...', start => 0, duration => 4.0 }, ... ],
		duration => 180.5,          # seconds, may be 0 if the manifest has none
		bandwidth => 1234567,       # bits per second, from the manifest
		sampleRate => 96000,        # from the manifest, if given
	}

=cut

sub parseManifest {
	my ($xml, $manifestUrl) = @_;

	return (undef, 'empty DASH manifest') unless defined $xml && $xml =~ /\S/;
	return (undef, 'DASH manifest is too large') if length $xml > MAX_MANIFEST_SIZE;

	$xml =~ s/^(?:\xEF\xBB\xBF|\x{FEFF})//;

	# XML::Simple treats a string without "<" as a file name. Refuse DTDs, so no
	# entity in a remote manifest can make the parser read local files.
	return (undef, 'DASH manifest is not XML') unless $xml =~ /^\s*(?:<\?xml[^>]*\?>\s*)?</;
	return (undef, 'DASH manifest with a DTD is not supported') if $xml =~ /<!(?:DOCTYPE|ENTITY)/i;

	my $mpd = eval {
		XML::Simple::XMLin($xml,
			ForceArray => 1,
			KeyAttr    => [],
			KeepRoot   => 1,
			ContentKey => 'content',
		);
	};
	return (undef, "DASH manifest is not valid XML") if $@ || ref $mpd ne 'HASH';

	my ($rootName) = keys %$mpd;
	return (undef, 'not a DASH manifest') unless $rootName && _local($rootName) eq 'MPD';
	$mpd = $mpd->{$rootName}->[0];
	return (undef, 'not a DASH manifest') unless ref $mpd eq 'HASH';

	my $type = $mpd->{type} || 'static';
	return (undef, 'live DASH streams are not supported') if $type ne 'static';

	my $periods = _children($mpd, 'Period');
	return (undef, 'DASH manifest has no period') unless @$periods;
	return (undef, 'DASH manifests with more than one period are not supported') if @$periods > 1;
	my $period = $periods->[0];

	my $duration = _isoDuration($mpd->{mediaPresentationDuration})
		|| _isoDuration($period->{duration})
		|| 0;

	# pick the clear FLAC representation with the highest bandwidth
	my ($best, $bestSet);
	foreach my $set (@{ _children($period, 'AdaptationSet') }) {
		next if @{ _children($set, 'ContentProtection') };

		foreach my $rep (@{ _children($set, 'Representation') }) {
			next if @{ _children($rep, 'ContentProtection') };

			my $codecs = lc($rep->{codecs} || $set->{codecs} || '');
			next unless $codecs =~ /^\s*flac\s*$/;

			if (!$best || ($rep->{bandwidth} || 0) > ($best->{bandwidth} || 0)) {
				($best, $bestSet) = ($rep, $set);
			}
		}
	}

	return (undef, 'DASH manifest has no unprotected FLAC stream') unless $best;

	# BaseURL can appear on every level, each one relative to the one above
	my $base = $manifestUrl;
	foreach my $level ($mpd, $period, $bestSet, $best) {
		my $baseUrl = _text(_children($level, 'BaseURL')->[0]);
		next unless defined $baseUrl && $baseUrl ne '';
		$base = defined $base ? URI->new_abs($baseUrl, $base)->as_string : $baseUrl;
	}

	my $vars = {
		RepresentationID => $best->{id},
		Bandwidth        => $best->{bandwidth},
	};

	my ($plan, $error);

	my @levels    = ($period, $bestSet, $best);
	my @templates = grep { $_ } map { _children($_, 'SegmentTemplate')->[0] } @levels;
	my @lists     = grep { $_ } map { _children($_, 'SegmentList')->[0] } @levels;

	# the most specific level that says how segments are addressed wins
	my ($addressing) = grep { $_ } map {
		  @{ _children($_, 'SegmentTemplate') } ? 'template'
		: @{ _children($_, 'SegmentList') }     ? 'list'
		: @{ _children($_, 'SegmentBase') }     ? 'base'
		: undef
	} reverse @levels;

	if (!$addressing) {
		return (undef, 'DASH manifest has no segment information');
	}
	elsif ($addressing eq 'template') {
		($plan, $error) = _fromTemplate(\@templates, $vars, $duration);
	}
	elsif ($addressing eq 'list') {
		($plan, $error) = _fromList(\@lists, $duration);
	}
	else {
		return (undef, 'DASH byte-range addressing (SegmentBase) is not supported');
	}

	return (undef, $error) unless $plan;

	foreach my $item ($plan, @{ $plan->{segments} }) {
		my $key = $item == $plan ? 'init' : 'url';
		my $url = _absolute($item->{$key}, $base);
		return (undef, 'DASH segment URL is not an http(s) URL') unless $url;
		$item->{$key} = $url;
	}

	$plan->{duration} ||= 0;
	if (!$plan->{duration} && @{ $plan->{segments} }) {
		my $last = $plan->{segments}->[-1];
		$plan->{duration} = $last->{start} + $last->{duration};
	}

	$plan->{bandwidth}  = $best->{bandwidth} || 0;
	$plan->{sampleRate} = $best->{audioSamplingRate} || $bestSet->{audioSamplingRate};

	return $plan;
}

=head2 segmentForTime( $plan, $seconds )

Returns the index of the segment that contains C<$seconds>, or the number of
segments if C<$seconds> is past the end.

=cut

sub segmentForTime {
	my ($plan, $seconds) = @_;

	my $segments = $plan->{segments};
	return 0 unless $seconds && $seconds > 0;

	for my $i (0 .. $#$segments) {
		my $s = $segments->[$i];
		return $i if $seconds < $s->{start} + $s->{duration};
	}

	return scalar @$segments;
}

=head2 flacHeader( $initSegment, $partial )

Returns C<("fLaC" . metadata blocks, \%streamInfo)> built from the C<dfLa> box
of an fMP4 initialization segment, or C<(undef, $error)>.

With C<$partial> (the stream starts after a seek), the total sample count and
MD5 in STREAMINFO are cleared, so a decoder doesn't expect the whole track.

=cut

sub flacHeader {
	my ($data, $partial) = @_;

	return (undef, 'DASH init segment is empty') unless defined $data && length $data;

	my $dfla = _findBox(\$data, 0, length $data, [qw(moov trak mdia minf stbl stsd fLaC dfLa)]);
	return (undef, 'DASH init segment has no FLAC metadata') unless $dfla;

	my ($start, $end) = @$dfla;
	return (undef, 'DASH FLAC metadata is truncated') if $end - $start < 4 + 4 + 34;
	return (undef, 'DASH FLAC metadata version is not supported') if ord(substr($data, $start, 1)) != 0;

	my $blocks = substr($data, $start + 4, $end - $start - 4);

	# validate the metadata block chain, and make sure the last block is flagged
	my $pos = 0;
	my $lastStart;
	my $count = 0;
	while ($pos + 4 <= length $blocks) {
		my $head = unpack('N', substr($blocks, $pos, 4));
		my $type = ($head >> 24) & 0x7f;
		my $len  = $head & 0xffffff;

		return (undef, 'DASH FLAC metadata has no STREAMINFO') if $count == 0 && ($type != 0 || $len != 34);
		return (undef, 'DASH FLAC metadata is truncated') if $pos + 4 + $len > length $blocks;

		$lastStart = $pos;
		$pos += 4 + $len;
		last if $head & 0x80000000;
		return (undef, 'DASH FLAC metadata is invalid') if ++$count > 64;
	}

	return (undef, 'DASH FLAC metadata is truncated') unless defined $lastStart;

	$blocks = substr($blocks, 0, $pos);
	substr($blocks, $lastStart, 1) = chr(ord(substr($blocks, $lastStart, 1)) | 0x80);

	# STREAMINFO: 16 bit min/max block, 24 bit min/max frame, then 20 bit rate,
	# 3 bit channels-1, 5 bit bps-1, 36 bit total samples
	my ($hi, $lo) = unpack('NN', substr($blocks, 4 + 10, 8));
	my $info = {
		samplerate    => $hi >> 12,
		channels      => (($hi >> 9) & 0x7) + 1,
		samplesize    => (($hi >> 4) & 0x1f) + 1,
		total_samples => ($hi & 0xf) * 4294967296 + $lo,
	};

	# time unit of the sample durations in media segments; normally the sample rate
	$info->{timescale} = _timescale(\$data) || $info->{samplerate};

	if ($partial) {
		# STREAMINFO payload starts at 4: total samples are the low 36 bits of
		# bytes 13..17, the MD5 is bytes 18..33
		substr($blocks, 4 + 13, 1) = chr(ord(substr($blocks, 4 + 13, 1)) & 0xf0);
		substr($blocks, 4 + 14, 4) = "\0" x 4;
		substr($blocks, 4 + 18, 16) = "\0" x 16;
	}

	return ('fLaC' . $blocks, $info);
}

=head2 flacFrames( $mediaSegment )

Returns the FLAC frames in the C<mdat> boxes of an fMP4 media segment, or
C<(undef, $error)>.

=cut

sub flacFrames {
	my ($data) = @_;

	return (undef, 'DASH media segment is empty') unless defined $data && length $data;

	my $frames = '';
	my $pos = 0;
	my $len = length $data;

	while ($pos < $len) {
		my ($type, $start, $end) = _box(\$data, $pos, $len);
		return (undef, 'DASH media segment is truncated') unless defined $type;

		$frames .= substr($data, $start, $end - $start) if $type eq 'mdat';
		$pos = $end;
	}

	# FLAC frame sync code is 0xFFF8 or 0xFFF9
	return (undef, 'DASH media segment has no FLAC frames')
		unless length $frames >= 2 && (unpack('n', $frames) & 0xfffe) == 0xfff8;

	return $frames;
}

=head2 skipFrames( \$mediaSegment, $frames, $seconds, $timescale )

Drops the FLAC frames (from C<flacFrames>) that end within the first C<$seconds>
of the segment, for a seek into the segment. C<$timescale> is the unit of the
segment's sample durations (C<timescale> from C<flacHeader>). Returns the
remaining frames and the seconds dropped. If the segment's sample table
doesn't match the frames, nothing is dropped.

=cut

sub skipFrames {
	my ($ref, $frames, $seconds, $timescale) = @_;

	return ($frames, 0) unless $seconds && $seconds > 0 && $timescale && $timescale > 0;

	my $samples = _samples($ref) or return ($frames, 0);

	my $bytes = 0;
	$bytes += $_->[0] for @$samples;
	return ($frames, 0) unless $bytes == length $frames;

	my $time = 0;
	$bytes = 0;
	for (@$samples) {
		last if $time + $_->[1] > $seconds * $timescale;
		$bytes += $_->[0];
		$time  += $_->[1];
	}

	# never drop everything, and only cut at a frame's sync code
	return ($frames, 0) unless $bytes < length $frames && (unpack('n', substr($frames, $bytes, 2)) & 0xfffe) == 0xfff8;

	return (substr($frames, $bytes), $time / $timescale);
}

# --- MPD helpers ---

sub _fromTemplate {
	my ($templates, $vars, $duration) = @_;

	# attributes are inherited from Period to AdaptationSet to Representation
	my %attr = map { %$_ } map { _attributes($_) } @$templates;
	my ($timeline) = grep { $_ } map { _children($_, 'SegmentTimeline')->[0] } reverse @$templates;

	my $timescale   = $attr{timescale} // 1;
	my $startNumber = $attr{startNumber} // 1;
	my $pto         = $attr{presentationTimeOffset} // 0;

	return (undef, 'DASH segment template is invalid')
		unless _uint($timescale) && $timescale > 0 && _uint($startNumber) && _uint($pto);
	return (undef, 'DASH segment template has no initialization segment') unless $attr{initialization};
	return (undef, 'DASH segment template has no media segments') unless $attr{media};

	my $count;
	if (defined $attr{endNumber}) {
		return (undef, 'DASH segment template is invalid') unless _uint($attr{endNumber}) && $attr{endNumber} >= $startNumber;
		$count = $attr{endNumber} - $startNumber + 1;
	}

	my ($times, $error) = _segmentTimes($timeline, $attr{duration}, $timescale, $pto, $duration, $count);
	return (undef, $error) unless $times;
	splice(@$times, $count) if $count && @$times > $count;

	my $init = _substitute($attr{initialization}, $vars);
	return (undef, 'DASH segment template is not supported') unless defined $init;

	my @segments;
	for my $i (0 .. $#$times) {
		my ($t, $d) = @{ $times->[$i] };

		my $url = _substitute($attr{media}, { %$vars, Number => $startNumber + $i, Time => $t });
		return (undef, 'DASH segment template is not supported') unless defined $url;

		push @segments, {
			url      => $url,
			start    => ($t - $pto) / $timescale,
			duration => $d / $timescale,
		};
	}

	return { init => $init, segments => \@segments, duration => $duration };
}

sub _fromList {
	my ($lists, $duration) = @_;

	my %attr = map { %$_ } map { _attributes($_) } @$lists;
	my ($timeline) = grep { $_ } map { _children($_, 'SegmentTimeline')->[0] } reverse @$lists;
	my ($initNode) = grep { $_ } map { _children($_, 'Initialization')->[0] } reverse @$lists;
	my ($list)     = grep { @{ _children($_, 'SegmentURL') } } reverse @$lists;

	return (undef, 'DASH segment list has no initialization segment') unless $initNode && $initNode->{sourceURL};
	return (undef, 'DASH byte ranges are not supported') if defined $initNode->{range};
	return (undef, 'DASH segment list has no media segments') unless $list;

	my @urls;
	foreach my $node (@{ _children($list, 'SegmentURL') }) {
		return (undef, 'DASH byte ranges are not supported') if defined $node->{mediaRange};
		return (undef, 'DASH segment list entry has no URL') unless $node->{media};
		push @urls, $node->{media};
	}

	my $timescale = $attr{timescale} // 1;
	my $pto       = $attr{presentationTimeOffset} // 0;
	return (undef, 'DASH segment list is invalid') unless _uint($timescale) && $timescale > 0 && _uint($pto);

	my ($times, $error) = _segmentTimes($timeline, $attr{duration}, $timescale, $pto, $duration, scalar @urls);
	return (undef, $error) unless $times;

	my @segments;
	for my $i (0 .. $#urls) {
		my ($t, $d) = @{ $times->[$i] || return (undef, 'DASH segment list and timeline do not match') };
		push @segments, {
			url      => $urls[$i],
			start    => ($t - $pto) / $timescale,
			duration => $d / $timescale,
		};
	}

	return { init => $initNode->{sourceURL}, segments => \@segments, duration => $duration };
}

# Returns [ [ time, duration ], ... ] in timescale units.
sub _segmentTimes {
	my ($timeline, $segDuration, $timescale, $pto, $duration, $count) = @_;

	my @times;

	if ($timeline) {
		my $t = $pto;
		my $end = $duration ? $pto + $duration * $timescale : undef;

		my $entries = _children($timeline, 'S');
		for my $n (0 .. $#$entries) {
			my $s = $entries->[$n];

			return (undef, 'DASH segment timeline is invalid')
				unless _uint($s->{d}) && $s->{d} > 0 && (!defined $s->{t} || _uint($s->{t}));

			$t = $s->{t} if defined $s->{t};

			my $repeat = defined $s->{r} ? $s->{r} : 0;
			return (undef, 'DASH segment timeline is invalid') unless $repeat =~ /^-?\d+$/;

			if ($repeat < 0) {
				# repeat until the next S element, or the end of the period
				my $next = $entries->[$n + 1];
				my $until = $next && defined $next->{t} ? $next->{t} : $end;
				return (undef, 'DASH segment timeline is open-ended') unless defined $until;
				$repeat = ceil(($until - $t) / $s->{d}) - 1;
			}

			# check before looping: a huge repeat count must neither run long nor overflow the range
			# (written so that a NaN from huge timeline times fails it, too)
			return (undef, 'DASH manifest has too many segments') unless $repeat < MAX_SEGMENTS - @times;

			for (0 .. $repeat) {
				push @times, [ $t, $s->{d} ];
				$t += $s->{d};
			}
		}
	}
	elsif ($segDuration) {
		return (undef, 'DASH segment duration is invalid') unless _uint($segDuration) && $segDuration > 0;

		my $n = $count;
		if (!$n) {
			return (undef, 'DASH manifest has no duration') unless $duration;
			$n = ceil($duration * $timescale / $segDuration - 1e-9);
		}
		return (undef, 'DASH manifest has too many segments') if $n > MAX_SEGMENTS;

		@times = map { [ $pto + $_ * $segDuration, $segDuration ] } 0 .. $n - 1;
	}
	elsif ($count && $count == 1 && $duration) {
		@times = ([ $pto, $duration * $timescale ]);
	}
	else {
		return (undef, 'DASH manifest has no segment durations');
	}

	return (undef, 'DASH manifest has no segments') unless @times;

	return \@times;
}

# $RepresentationID$, $Bandwidth$, $Number$, $Time$ (optionally %0Nd), and $$
sub _substitute {
	my ($template, $vars) = @_;

	my $ok = 1;

	$template =~ s{\$(\w*)(%0?(\d*)d)?\$}{
		my ($name, $format, $width) = ($1, $2, $3);

		if ($name eq '') {
			'$';
		}
		elsif (!defined $vars->{$name}) {
			$ok = 0;
			'';
		}
		elsif ($format) {
			$ok = 0 if $name eq 'RepresentationID' || ($width ne '' && $width > 16);
			sprintf("%0" . ($width || 1) . "d", $vars->{$name});
		}
		else {
			$vars->{$name};
		}
	}ge;

	return $ok ? $template : undef;
}

sub _absolute {
	my ($url, $base) = @_;

	return unless defined $url && $url ne '';

	my $uri = defined $base ? URI->new_abs($url, $base) : URI->new($url);
	return unless $uri->scheme && $uri->scheme =~ /^https?$/i;

	return $uri->as_string;
}

# ISO 8601 durations as used by DASH, e.g. PT3M25.5S or P1DT2H
sub _isoDuration {
	my $value = shift;

	return 0 unless defined $value
		&& $value =~ /^P(?:(\d+(?:\.\d+)?)D)?(?:T(?:(\d+(?:\.\d+)?)H)?(?:(\d+(?:\.\d+)?)M)?(?:(\d+(?:\.\d+)?)S)?)?$/;

	return ($1 || 0) * 86400 + ($2 || 0) * 3600 + ($3 || 0) * 60 + ($4 || 0);
}

# XML::Simple helpers: elements may carry a namespace prefix
sub _local { my $name = shift; $name =~ s/^.*://; $name }

sub _children {
	my ($node, $name) = @_;

	return [] unless ref $node eq 'HASH';

	foreach my $key (keys %$node) {
		next unless _local($key) eq $name;
		my $value = $node->{$key};
		return ref $value eq 'ARRAY' ? [ map { ref $_ ? $_ : { 'content' => $_ } } @$value ] : [];
	}

	return [];
}

sub _attributes {
	my $node = shift;
	return { map { $_ => $node->{$_} } grep { !ref $node->{$_} && $_ ne 'content' } keys %$node };
}

sub _text {
	my $node = shift;
	return unless $node;
	my $text = ref $node ? $node->{'content'} : $node;
	return unless defined $text;
	$text =~ s/^\s+|\s+$//g;
	return $text;
}

sub _uint { defined $_[0] && $_[0] =~ /^\d+$/ }

# --- ISO BMFF helpers ---

# Returns (type, payload start, payload end) for the box at $pos.
sub _box {
	my ($ref, $pos, $limit) = @_;

	return if $pos + 8 > $limit;

	my ($size, $type) = unpack('Na4', substr($$ref, $pos, 8));
	my $header = 8;

	if ($size == 1) {
		return if $pos + 16 > $limit;
		my ($hi, $lo) = unpack('NN', substr($$ref, $pos + 8, 8));
		$size = $hi * 4294967296 + $lo;
		$header = 16;
	}
	elsif ($size == 0) {
		$size = $limit - $pos;
	}

	return if $size < $header || $pos + $size > $limit;

	return ($type, $pos + $header, $pos + $size);
}

# [ size, duration ] of each sample (FLAC frame) of a media segment's only
# track run, or undef. Missing values come from the track fragment's defaults.
sub _samples {
	my $ref = shift;

	my $tfhd = _findBox($ref, 0, length $$ref, [qw(moof traf tfhd)]) or return;
	my $trun = _findBox($ref, 0, length $$ref, [qw(moof traf trun)]) or return;
	return if $tfhd->[1] - $tfhd->[0] < 8 || $trun->[1] - $trun->[0] < 8;

	# tfhd: base data offset, sample description index, default duration, default size
	my $flags = unpack('N', substr($$ref, $tfhd->[0], 4)) & 0xffffff;
	my $pos = $tfhd->[0] + 8 + ($flags & 0x1 ? 8 : 0) + ($flags & 0x2 ? 4 : 0);
	my %default;
	for ([ 0x8, 'duration' ], [ 0x10, 'size' ]) {
		next unless $flags & $_->[0];
		return if $pos + 4 > $tfhd->[1];
		$default{$_->[1]} = unpack('N', substr($$ref, $pos, 4));
		$pos += 4;
	}

	# trun: data offset, first sample flags, then per sample duration, size, flags, time offset
	($flags, my $count) = unpack('NN', substr($$ref, $trun->[0], 8));
	$flags &= 0xffffff;
	$pos = $trun->[0] + 8 + ($flags & 0x1 ? 4 : 0) + ($flags & 0x4 ? 4 : 0);
	my @fields = grep { $flags & $_ } 0x100, 0x200, 0x400, 0x800;
	return if $count > 65536 || $pos + $count * 4 * @fields > $trun->[1];

	my @samples;
	for (1 .. $count) {
		my %s;
		@s{@fields} = unpack('N*', substr($$ref, $pos, 4 * @fields));
		$pos += 4 * @fields;
		my $size     = $s{0x200} // $default{size};
		my $duration = $s{0x100} // $default{duration};
		return unless defined $size && defined $duration;
		push @samples, [ $size, $duration ];
	}

	return \@samples;
}

# The media timescale from the init segment's mdhd box, or undef.
sub _timescale {
	my $ref = shift;

	my $mdhd = _findBox($ref, 0, length $$ref, [qw(moov trak mdia mdhd)]) or return;

	# version 1 has 64 bit creation and modification times
	my $pos = $mdhd->[0] + (ord(substr($$ref, $mdhd->[0], 1)) == 1 ? 20 : 12);
	return if $pos + 4 > $mdhd->[1];

	return unpack('N', substr($$ref, $pos, 4)) || undef;
}

# Bytes before child boxes in a few container boxes.
my %childOffset = (
	stsd => 8,      # version, flags, entry count
	fLaC => 28,     # SampleEntry + AudioSampleEntry fields
);

sub _findBox {
	my ($ref, $pos, $limit, $path) = @_;

	my ($want, @rest) = @$path;

	while ($pos < $limit) {
		my ($type, $start, $end) = _box($ref, $pos, $limit);
		return unless defined $type;

		if ($type eq $want) {
			return [ $start, $end ] unless @rest;
			my $found = _findBox($ref, $start + ($childOffset{$type} || 0), $end, \@rest);
			return $found if $found;
		}

		$pos = $end;
	}

	return;
}

1;
