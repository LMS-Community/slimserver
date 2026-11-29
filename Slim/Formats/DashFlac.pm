package Slim::Formats::DashFlac;

# Lyrion Music Server Copyright 2026 Lyrion Community.
# This program is free software; you can redistribute it and/or
# modify it under the terms of the GNU General Public License,
# version 2.

# Rebuild one static MPEG-DASH manifest of fragmented FLAC as a normal FLAC
# byte stream: STREAMINFO (and any other metadata) from the init segment's
# dfLa box, then the mdat frames of each media segment. Players that already
# play FLAC need no new codec. See https://github.com/LMS-Community/slimserver/issues/1741
#
# This is not a general DASH player. It does not handle video, live streams,
# bitrate switching, DRM, or byte-range indexes.

use strict;
use warnings;

use Cwd ();
use File::Spec;
use HTTP::Tiny ();

use constant MANIFEST_MAX      => 2 * 1024 * 1024;
use constant SEGMENT_MAX       => 32 * 1024 * 1024;
use constant SEGMENT_COUNT_MAX => 20000;

my %BOX_CONTAINER = map { $_ => 1 } qw(
	moov trak mdia minf stbl stsd dinf udta mvex moof traf edts meta
);

sub stream_to {
	my ($source, $start, $fh, %opt) = @_;

	die "DASH output is missing\n" unless defined $fh;
	binmode $fh;

	my $fetch = $opt{fetch};
	my $http;
	if (!$fetch) {
		$http = _http_client($opt{insecure});
		$fetch = sub { _default_fetch($_[0], $http) };
	}

	my ($xml, $origin) = _load_source($source, $fetch, \%opt, $http);
	my $plan = _plan($xml, $origin);
	my $start_units = _start_units($start, $plan->{timescale});

	# The path check also runs when the plan is built. Check again at open
	# time so a symlink swapped in afterwards cannot leave the directory.
	my $read = $fetch;
	if (!$origin->{remote} && $origin->{dir}) {
		my $dir = $origin->{dir};
		$read = sub {
			my $url = shift;
			if (!defined $url || $url !~ m{\Ahttps?://}i) {
				die "DASH segment is outside the manifest\n" unless defined $url && _within($dir, $url);
			}
			return $fetch->($url);
		};
	}

	my $init = $read->($plan->{init});
	die "DASH init segment is empty\n" unless defined $init && length $init;
	my $meta = _flac_metadata($init);
	return 0 unless _emit($fh, 'fLaC' . $meta);

	foreach my $seg (@{ $plan->{segments} }) {
		next if $seg->{end_units} <= $start_units;
		my $media = $read->($seg->{url});
		die "DASH media segment is empty\n" unless defined $media && length $media;
		my $audio = _mdat_audio($media);
		return 0 unless _emit($fh, $audio);
	}

	return 1;
}

sub _load_source {
	my ($source, $fetch, $opt, $http) = @_;

	if (ref $source eq 'SCALAR') {
		return ($$source, _origin_from_base($opt->{base} // ''));
	}

	my $clean = $source;
	$clean =~ s/\A["']|["']\z//g;

	if ($clean =~ m{\Ahttps?://}i) {
		my $xml;
		my $final = $clean;
		if ($http) {
			($xml, $final) = _http_get($http, $clean);
			$final = $clean unless defined $final && $final =~ m{\Ahttps?://}i;
		}
		else {
			$xml = $fetch->($clean);
		}
		die "DASH manifest is empty\n" unless defined $xml && length $xml;
		die "DASH data is too large\n" if length $xml > MANIFEST_MAX;
		return ($xml, { remote => 1, dir => undef, base => $final });
	}

	my $path = _as_path($clean);
	die "cannot read DASH data\n" unless defined $path && $path ne '';
	my $xml = _read_file($path, MANIFEST_MAX);
	return ($xml, _origin_from_base($path));
}

sub _origin_from_base {
	my $base = shift;

	if (!defined $base || $base eq '') {
		return { remote => 0, dir => undef, base => '' };
	}

	if ($base =~ m{\Ahttps?://}i) {
		return { remote => 1, dir => undef, base => $base };
	}

	my $path = _as_path($base);
	die "DASH segment URL is not supported\n" unless defined $path && $path ne '';

	my ($vol, $dirs) = File::Spec->splitpath($path);
	return {
		remote => 0,
		dir    => File::Spec->catpath($vol, $dirs, ''),
		base   => $path,
	};
}

sub _plan {
	my ($xml, $origin) = @_;

	my $root = _parse_xml($xml);
	die "DASH manifest is not an MPD\n" unless $root && $root->{name} eq 'MPD';

	my $type = $root->{attrs}{type} || 'static';
	die "DASH manifest is not a static stream\n" if $type ne 'static';

	my $mpd_seconds = _pt_seconds($root->{attrs}{mediaPresentationDuration});
	my @periods = _kids($root, 'Period');
	die "DASH manifest has no period\n" unless @periods;

	my @usable;
	my $saw_flac = 0;
	my $saw_protected = 0;

	foreach my $period (@periods) {
		my $protected_period = _has_protection($period);
		foreach my $aset (_kids($period, 'AdaptationSet')) {
			my $content_type = $aset->{attrs}{contentType} || '';
			next if $content_type eq 'video';
			my $protected_set = $protected_period || _has_protection($aset);

			foreach my $rep (_kids($aset, 'Representation')) {
				my $codecs = $rep->{attrs}{codecs} || $aset->{attrs}{codecs} || '';
				next if $codecs !~ /flac/i;
				my $mime = $rep->{attrs}{mimeType} || $aset->{attrs}{mimeType} || '';
				next if $mime =~ m{\Avideo/}i;

				$saw_flac = 1;
				if ($protected_set || _has_protection($rep)) {
					$saw_protected = 1;
					next;
				}

				push @usable, {
					root   => $root,
					period => $period,
					aset   => $aset,
					rep    => $rep,
				};
			}
		}
	}

	die "DASH manifest is protected\n" if !@usable && $saw_protected;
	die "DASH manifest has no FLAC stream\n" unless @usable;

	my %period_ids;
	$period_ids{$_->{period}} = 1 foreach @usable;
	die "DASH manifest has more than one FLAC period\n" if keys(%period_ids) > 1;

	my $best = $usable[0];
	foreach my $cand (@usable) {
		if (_bandwidth($cand->{rep}) > _bandwidth($best->{rep})) {
			$best = $cand;
		}
	}

	my $base = $origin->{base};
	foreach my $el ($root, $best->{period}, $best->{aset}, $best->{rep}) {
		my ($base_el) = _kids($el, 'BaseURL');
		next unless $base_el && defined $base_el->{text};
		my $text = $base_el->{text};
		$text =~ s/\A\s+|\s+\z//g;
		next if $text eq '';
		$base = _resolve($base, $text);
	}
	my $resolve_origin = { %$origin, base => $base };

	my $period_seconds = _pt_seconds($best->{period}{attrs}{duration}) || $mpd_seconds;
	my $rep_id = $best->{rep}{attrs}{id};
	$rep_id = '' unless defined $rep_id;
	my $bandwidth = _bandwidth($best->{rep});

	my ($init, $timescale, $pto, $pieces) = _segment_pieces(
		$best->{rep}, $best->{aset}, $best->{period}, $period_seconds, $rep_id, $bandwidth
	);

	die "DASH manifest timescale is not supported\n" unless $timescale && $timescale > 0;

	my $init_url = _accept_url($resolve_origin, $init);
	my @segments;
	foreach my $piece (@$pieces) {
		push @segments, {
			url       => _accept_url($resolve_origin, $piece->{url}),
			end_units => $piece->{t} + $piece->{d} - $pto,
		};
	}

	return {
		init      => $init_url,
		timescale => $timescale,
		segments  => \@segments,
	};
}

sub _segment_pieces {
	my ($rep, $aset, $period, $seconds, $rep_id, $bandwidth) = @_;

	my $template = _merged_child($rep, $aset, $period, 'SegmentTemplate');
	if ($template) {
		return _from_template($template, $seconds, $rep_id, $bandwidth);
	}

	my $list = _merged_child($rep, $aset, $period, 'SegmentList');
	if ($list) {
		return _from_list($list, $seconds, $rep_id, $bandwidth);
	}

	if (_kids($rep, 'SegmentBase') || _kids($aset, 'SegmentBase') || _kids($period, 'SegmentBase')) {
		die "DASH byte ranges are not supported\n";
	}

	die "DASH manifest has no segment template\n";
}

sub _merged_child {
	my ($rep, $aset, $period, $name) = @_;

	my ($rep_el) = _kids($rep, $name);
	my ($set_el) = _kids($aset, $name);
	my ($period_el) = _kids($period, $name);
	my @layers = grep { $_ } ($period_el, $set_el, $rep_el);
	return unless @layers;

	my %attrs;
	my @timeline;
	my @inits;
	my @urls;
	foreach my $layer (@layers) {
		%attrs = (%attrs, %{ $layer->{attrs} });
		my @layer_timeline = _kids($layer, 'SegmentTimeline');
		@timeline = @layer_timeline if @layer_timeline;
		my @layer_inits = _kids($layer, 'Initialization');
		@inits = @layer_inits if @layer_inits;
		my @layer_urls = _kids($layer, 'SegmentURL');
		@urls = @layer_urls if @layer_urls;
	}

	my @nested = @timeline ? @timeline : (@inits, @urls);
	return {
		name     => $name,
		attrs    => \%attrs,
		children => \@nested,
		text     => '',
	};
}

sub _from_template {
	my ($template, $seconds, $rep_id, $bandwidth) = @_;

	my $attrs = $template->{attrs};
	my $timescale = $attrs->{timescale} || 1;
	die "DASH manifest timescale is not supported\n" if $timescale !~ /\A\d+\z/ || $timescale <= 0;
	my $pto = $attrs->{presentationTimeOffset} || 0;
	die "DASH manifest timescale is not supported\n" if $pto !~ /\A\d+\z/;
	my $start_number = defined $attrs->{startNumber} ? $attrs->{startNumber} : 1;
	die "DASH manifest has no segments\n" if $start_number !~ /\A\d+\z/;

	my $init = $attrs->{initialization} // '';
	my $media = $attrs->{media} // '';
	die "DASH manifest has no initialization segment\n" if $init eq '';
	die "DASH manifest has no segments\n" if $media eq '';
	_reject_range($attrs);
	$attrs->{timescale} = $timescale;

	my @pieces = _timeline_pieces($template, $attrs, $seconds, $start_number);
	my @out;
	my $number = $start_number;
	foreach my $piece (@pieces) {
		push @out, {
			url => _apply_template($media, $rep_id, $bandwidth, $number, $piece->{t}),
			t   => $piece->{t},
			d   => $piece->{d},
		};
		$number++;
	}

	my $init_url = _apply_template($init, $rep_id, $bandwidth, $start_number, $pieces[0]{t});
	# S@t is on the sample timeline, so the period offset applies. With
	# @duration and no timeline the first segment already starts at the period.
	my ($timeline) = _kids($template, 'SegmentTimeline');
	my $offset = $timeline ? $pto + 0 : 0;
	return ($init_url, $timescale + 0, $offset, \@out);
}

sub _timeline_pieces {
	my ($template, $attrs, $seconds, $start_number) = @_;

	my ($timeline) = _kids($template, 'SegmentTimeline');
	my @pieces;

	if ($timeline) {
		my $t = 0;
		my $have_t = 0;
		foreach my $s (_kids($timeline, 'S')) {
			my $d = $s->{attrs}{d};
			die "DASH manifest has no segment duration\n" if !defined $d || $d !~ /\A\d+\z/ || $d <= 0;
			my $repeat = defined $s->{attrs}{r} ? $s->{attrs}{r} : 0;
			die "DASH timeline repeat is not supported\n" if $repeat !~ /\A-?\d+\z/ || $repeat < 0;
			if (defined $s->{attrs}{t}) {
				die "DASH manifest has no segment duration\n" if $s->{attrs}{t} !~ /\A\d+\z/;
				$t = $s->{attrs}{t} + 0;
				$have_t = 1;
			}
			elsif (!$have_t) {
				$have_t = 1;
			}

			foreach my $i (0 .. $repeat) {
				push @pieces, { t => $t, d => $d + 0 };
				die "DASH manifest has too many segments\n" if @pieces > SEGMENT_COUNT_MAX;
				$t += $d;
			}
		}
	}
	else {
		my $d = $attrs->{duration};
		die "DASH manifest has no segment timeline\n" if !defined $d || $d !~ /\A\d+\z/ || $d <= 0;
		my $count;
		if (defined $attrs->{endNumber} && $attrs->{endNumber} =~ /\A\d+\z/) {
			$count = $attrs->{endNumber} - $start_number + 1;
		}
		else {
			die "DASH manifest has no segment timeline\n" unless $seconds && $seconds > 0;
			my $total = int($seconds * $attrs->{timescale} + 0.5);
			$count = int(($total + $d - 1) / $d);
		}
		die "DASH manifest has no segments\n" if $count < 1;
		die "DASH manifest has too many segments\n" if $count > SEGMENT_COUNT_MAX;
		my $t = 0;
		foreach (1 .. $count) {
			push @pieces, { t => $t, d => $d + 0 };
			$t += $d;
		}
	}

	die "DASH manifest has no segments\n" unless @pieces;
	return @pieces;
}

sub _from_list {
	my ($list, $seconds, $rep_id, $bandwidth) = @_;

	my $attrs = $list->{attrs};
	my $timescale = $attrs->{timescale} || 1;
	die "DASH manifest timescale is not supported\n" if $timescale !~ /\A\d+\z/ || $timescale <= 0;
	my $pto = $attrs->{presentationTimeOffset} || 0;
	die "DASH manifest timescale is not supported\n" if $pto !~ /\A\d+\z/;
	_reject_range($attrs);

	my ($init_el) = _kids($list, 'Initialization');
	my $init = $init_el ? ($init_el->{attrs}{sourceURL} // '') : ($attrs->{initialization} // '');
	die "DASH manifest has no initialization segment\n" if $init eq '';

	my @urls = _kids($list, 'SegmentURL');
	die "DASH manifest has no segments\n" unless @urls;
	die "DASH manifest has too many segments\n" if @urls > SEGMENT_COUNT_MAX;

	my $duration = $attrs->{duration};
	if (!defined $duration || $duration !~ /\A\d+\z/ || $duration <= 0) {
		die "DASH manifest has no segment duration\n" unless $seconds && $seconds > 0;
		$duration = int($seconds * $timescale / @urls);
		die "DASH manifest has no segment duration\n" if $duration <= 0;
	}

	my @pieces;
	my $t = 0;
	my $number = defined $attrs->{startNumber} ? $attrs->{startNumber} : 1;
	die "DASH manifest has no segments\n" if $number !~ /\A\d+\z/;

	foreach my $url_el (@urls) {
		_reject_range($url_el->{attrs});
		my $media = $url_el->{attrs}{media} // '';
		die "DASH manifest has no segments\n" if $media eq '';
		# SegmentURL@media is a plain URL, not a template. A "$" in a
		# signature must be left alone.
		push @pieces, {
			url => $media,
			t   => $t,
			d   => $duration + 0,
		};
		$t += $duration;
		$number++;
	}

	return ($init, $timescale + 0, 0, \@pieces);
}

sub _reject_range {
	my $attrs = shift;
	foreach my $key (qw(indexRange mediaRange)) {
		die "DASH byte ranges are not supported\n" if defined $attrs->{$key} && $attrs->{$key} ne '';
	}
}

sub _apply_template {
	my ($template, $rep_id, $bandwidth, $number, $time) = @_;

	# $$ is a literal dollar. Identifiers are recognized after that, so
	# $RepresentationID$$Number$ is two identifiers and $$Name is "$Name".
	my $out = '';
	while ($template =~ /\G([^\$]*)/gc) {
		$out .= $1;
		last if pos($template) >= length($template);
		if ($template =~ /\G\$\$/gc) {
			$out .= '$';
			next;
		}
		if ($template =~ /\G\$RepresentationID\$/gc) {
			$out .= $rep_id;
			next;
		}
		if ($template =~ /\G\$Bandwidth\$/gc) {
			$out .= $bandwidth;
			next;
		}
		if ($template =~ /\G\$Number(?:%(0?)(\d+)d)?\$/gc) {
			$out .= _format_number($1 // '', $2 // '', $number);
			next;
		}
		if ($template =~ /\G\$Time(?:%(0?)(\d+)d)?\$/gc) {
			$out .= _format_number($1 // '', $2 // '', $time);
			next;
		}
		die "DASH segment template is not supported\n";
	}
	return $out;
}

sub _format_number {
	my ($zero, $width, $number) = @_;

	die "DASH segment template is not supported\n" if $width ne '' && ($width < 1 || $width > 8);
	if ($zero eq '0' && $width ne '') {
		return sprintf("%0${width}d", $number);
	}
	return sprintf('%d', $number);
}

sub _accept_url {
	my ($origin, $url) = @_;

	$url = _resolve($origin->{base}, $url);
	return $url if $url =~ m{\Ahttps?://}i;

	die "DASH segment URL is not supported\n" if $origin->{remote} || !$origin->{dir};

	my $path = _as_path($url);
	die "DASH segment URL is not supported\n" if !defined $path || $path eq '' || $path =~ m{://};
	die "DASH segment is outside the manifest\n" unless _within($origin->{dir}, $path);
	return $path;
}

sub _resolve {
	my ($base, $rel) = @_;

	$rel =~ s/\A\s+|\s+\z//g;
	return $rel if $rel =~ m{\A[A-Za-z][A-Za-z0-9+.-]*://};
	return $rel if !defined $base || $base eq '';

	if ($rel =~ m{\A//}) {
		die "DASH segment URL is not supported\n" unless $base =~ m{\A(https?):}i;
		return "$1:$rel";
	}

	if ($base =~ m{\Ahttps?://}i) {
		if ($rel =~ m{\A/}) {
			my ($origin) = $base =~ m{\A(https?://[^/]+)}i;
			die "DASH segment URL is not supported\n" unless $origin;
			return $origin . $rel;
		}
		my $dir = $base;
		$dir =~ s/[#?].*//;
		if ($dir !~ m{/\z}) {
			if ($dir =~ m{\Ahttps?://[^/]+\z}i) {
				$dir .= '/';
			}
			else {
				$dir =~ s{/[^/]*$}{/};
			}
		}
		return _collapse_url($dir . $rel);
	}

	my $path = _as_path($base);
	$path = $base unless defined $path && $path ne '';
	return $rel if File::Spec->file_name_is_absolute($rel);

	my ($vol, $dirs) = File::Spec->splitpath($path);
	return File::Spec->rel2abs(File::Spec->catpath($vol, $dirs, $rel));
}

sub _collapse_url {
	my $url = shift;

	my ($prefix, $rest) = $url =~ m{\A(https?://[^/]+)(.*)\z}i;
	return $url unless defined $prefix;
	my ($path, $query) = $rest =~ m{\A([^?#]*)(.*)\z};
	my $trail = $path =~ m{/\z} ? '/' : '';
	my @parts = split m{/}, $path, -1;
	shift @parts while @parts && $parts[0] eq '';
	pop @parts while @parts && $parts[-1] eq '';
	my @out;
	foreach my $part (@parts) {
		if ($part eq '.') {
			next;
		}
		if ($part eq '..') {
			pop @out if @out;
			next;
		}
		# Keep an empty segment. Signed paths use "//" and it is not a dot segment.
		push @out, $part;
	}
	return $prefix . '/' . join('/', @out) . $trail . ($query // '');
}

sub _within {
	my ($dir, $path) = @_;

	my $root = Cwd::abs_path($dir);
	$root = File::Spec->rel2abs($dir) unless defined $root;
	my $abs = Cwd::abs_path($path);
	$abs = File::Spec->rel2abs($path) unless defined $abs;

	$root = File::Spec->canonpath($root);
	$abs = File::Spec->canonpath($abs);
	return 1 if $abs eq $root;

	my $rel = File::Spec->abs2rel($abs, $root);
	return 0 if $rel eq '' || File::Spec->file_name_is_absolute($rel);
	return 0 if $rel =~ /^\.\.(?:\/|\\|$)/;
	return 1;
}

sub _as_path {
	my $value = shift;

	return if !defined $value || $value =~ m{\Ahttps?://}i;
	my $path = $value;
	$path =~ s/\A["']|["']\z//g;
	if ($path =~ m{\Afile://}i) {
		$path =~ s{\Afile://}{}i;
		$path =~ s{\Alocalhost}{}i;
		$path =~ s{\A/([A-Za-z]:/)}{$1};
		$path =~ s/%([0-9A-Fa-f]{2})/chr(hex($1))/ge;
	}
	return $path;
}

sub _default_fetch {
	my ($url, $http) = @_;

	return _http_get($http, $url) if $url =~ m{\Ahttps?://}i;
	return _read_file($url, SEGMENT_MAX);
}

sub _read_file {
	my ($path, $max) = @_;

	my $size = -s $path;
	die "DASH data is too large\n" if defined $size && $size > $max;
	open my $fh, '<:raw', $path or die "cannot read DASH data\n";
	local $/;
	my $data = <$fh>;
	close $fh;
	die "cannot read DASH data\n" unless defined $data;
	die "DASH data is too large\n" if length $data > $max;
	return $data;
}

sub _http_client {
	my ($insecure) = @_;

	my %opt = (
		timeout    => 30,
		max_size   => SEGMENT_MAX,
		agent      => 'LyrionMusicServer/9.2',
		keep_alive => 1,
	);

	# HTTP::Tiny verifies only when asked, and it finds the system CA bundle
	# itself. Mozilla::CA is not installed on most Linux perls. The server's
	# insecureHTTPS pref is passed in by Bin/dash-flac.
	$opt{verify_SSL} = 1 unless $insecure;

	return HTTP::Tiny->new(%opt);
}

sub _http_get {
	my ($http, $url) = @_;

	my $res = $http->get($url);
	if (!$res->{success}) {
		my $status = $res->{status} || 0;
		if ($status == 599 && ($res->{content} || '') =~ /maximum allowed/i) {
			die "DASH data is too large\n";
		}
		die "DASH download failed ($status)\n";
	}

	my $body = $res->{content};
	die "DASH download failed (empty)\n" unless defined $body && length $body;
	my $final = $res->{url};
	$final = $url unless defined $final && $final =~ m{\Ahttps?://}i;
	return wantarray ? ($body, $final) : $body;
}

sub _emit {
	my ($fh, $bytes) = @_;

	return 1 if print $fh $bytes;
	return 0 if $!{EPIPE};
	die "cannot write FLAC stream\n";
}

sub _start_units {
	my ($start, $timescale) = @_;

	return 0 if !defined $start || $start eq '';
	die "DASH start time is not a number\n" if $start !~ /\A-?\d+(?:\.\d+)?\z/;
	return 0 if $start <= 0;
	return int($start * $timescale + 0.5);
}

sub _bandwidth {
	my $rep = shift;
	my $bandwidth = $rep->{attrs}{bandwidth};
	return 0 if !defined $bandwidth || $bandwidth !~ /\A\d+\z/;
	return $bandwidth + 0;
}

sub _has_protection {
	my $el = shift;
	return _kids($el, 'ContentProtection') ? 1 : 0;
}

sub _pt_seconds {
	my $value = shift // '';
	$value =~ s/\A\s+|\s+\z//g;
	return 0 if $value !~ /\APT(?:(\d+(?:\.\d+)?)H)?(?:(\d+(?:\.\d+)?)M)?(?:(\d+(?:\.\d+)?)S)?\z/i;
	return ($1 // 0) * 3600 + ($2 // 0) * 60 + ($3 // 0);
}

sub _flac_metadata {
	my $data = shift;

	my $payload = _walk_boxes($data, 0, length $data, 'dfLa', 0);
	$payload = _scan_dfla($data) unless defined $payload;
	die "DASH init segment has no FLAC metadata\n" unless defined $payload;
	return _metadata_blocks($payload);
}

sub _metadata_blocks {
	my $payload = shift;

	die "DASH init segment has no FLAC metadata\n" unless defined $payload && length $payload >= 42;
	die "DASH FLAC metadata version is not supported\n" if ord(substr($payload, 0, 1)) != 0;

	my $blocks = substr($payload, 4);
	my $off = 0;
	my $last_at;
	my $guard = 0;

	while ($off + 4 <= length $blocks) {
		die "DASH FLAC metadata is truncated\n" if ++$guard > 64;
		my $hdr = unpack('N', substr($blocks, $off, 4));
		my $len = $hdr & 0xffffff;
		my $last = $hdr >> 31;
		die "DASH FLAC metadata is truncated\n" if $len > length($blocks) - $off - 4;

		if ($off == 0) {
			my $type = ($hdr >> 24) & 0x7f;
			die "DASH FLAC metadata has no STREAMINFO\n" if $type != 0;
			die "DASH FLAC metadata is truncated\n" if $len < 34;
		}

		$last_at = $off;
		$off += 4 + $len;
		if ($last) {
			die "DASH FLAC metadata is truncated\n" if $off != length $blocks;
			return $blocks;
		}
	}

	die "DASH FLAC metadata is truncated\n" if $off != length($blocks) || !defined $last_at;
	my $flag = ord(substr($blocks, $last_at, 1));
	substr($blocks, $last_at, 1, chr($flag | 0x80));
	return $blocks;
}

sub _scan_dfla {
	my $data = shift;
	my $from = 0;

	while ((my $at = index($data, 'dfLa', $from)) >= 4) {
		my $start = $at - 4;
		my $size = unpack('N', substr($data, $start, 4));
		my $payload;

		if ($size == 1 && $start + 16 <= length $data) {
			my ($hi, $lo) = unpack('NN', substr($data, $start + 8, 8));
			if (!$hi && $lo >= 16 && $start + $lo <= length $data) {
				$payload = substr($data, $start + 16, $lo - 16);
			}
		}
		elsif ($size >= 12 && $start + $size <= length $data) {
			$payload = substr($data, $start + 8, $size - 8);
		}

		if (defined $payload && do { local $@; eval { _metadata_blocks($payload); 1 } }) {
			return $payload;
		}
		$from = $at + 4;
	}

	return;
}

sub _walk_boxes {
	my ($data, $offset, $end, $want, $depth) = @_;

	return if $depth > 16 || $offset < 0 || $end > length $data || $offset >= $end;

	while ($offset + 8 <= $end) {
		my ($size, $header, $type) = _box_header($data, $offset, $end);
		last unless defined $size;

		if ($type eq $want) {
			return substr($data, $offset + $header, $size - $header);
		}

		my $extra = 0;
		my $descend = 0;
		if ($type eq 'stsd') {
			$extra = 8;
			$descend = 1;
		}
		elsif ($type eq 'fLaC' || $type eq 'flac') {
			# AudioSampleEntry fixed fields before the dfLa child box.
			$extra = 28;
			$descend = 1;
		}
		elsif ($BOX_CONTAINER{$type}) {
			$descend = 1;
		}

		if ($descend && $offset + $header + $extra < $offset + $size) {
			my $found = _walk_boxes($data, $offset + $header + $extra, $offset + $size, $want, $depth + 1);
			return $found if defined $found;
		}

		$offset += $size;
	}

	return;
}

sub _mdat_audio {
	my $data = shift;
	my $audio = '';
	my $offset = 0;
	my $end = length $data;

	while ($offset + 8 <= $end) {
		my ($size, $header, $type) = _box_header($data, $offset, $end);
		die "DASH media segment is truncated\n" unless defined $size;
		if ($type eq 'mdat') {
			$audio .= substr($data, $offset + $header, $size - $header);
		}
		$offset += $size;
	}

	die "DASH media segment has no FLAC frames\n" if $audio eq '' || ord(substr($audio, 0, 1)) != 0xff;
	return $audio;
}

sub _box_header {
	my ($data, $offset, $end) = @_;

	return if $offset + 8 > $end;
	my $size = unpack('N', substr($data, $offset, 4));
	my $type = substr($data, $offset + 4, 4);
	my $header = 8;

	if ($size == 1) {
		return if $offset + 16 > $end;
		my ($hi, $lo) = unpack('NN', substr($data, $offset + 8, 8));
		return if $hi;
		$size = $lo;
		$header = 16;
	}
	elsif ($size == 0) {
		$size = $end - $offset;
	}

	return if $size < $header || $offset + $size > $end;
	return ($size, $header, $type);
}

sub _parse_xml {
	my $xml = shift;

	$xml =~ s/\A\xEF\xBB\xBF//;
	$xml =~ s/<!--.*?-->//sg;
	$xml =~ s/<\?.*?\?>//sg;
	$xml =~ s/<!DOCTYPE[^>]*>//ig;
	$xml =~ s{<!\[CDATA\[(.*?)\]\]>}{
		my $c = $1;
		$c =~ s/&/&amp;/g;
		$c =~ s/</&lt;/g;
		$c =~ s/>/&gt;/g;
		$c;
	}sge;

	my @stack;
	my $root;
	# Quoted attribute values may contain ">".
	while ($xml =~ /\G([^<]*)<((?:[^>"']|"[^"]*"|'[^']*')*)>/sg) {
		my ($text, $tag) = ($1, $2);
		if (@stack && $text =~ /\S/) {
			$stack[-1]{text} .= _unescape($text);
		}
		next if $tag =~ /\A!/;
		if ($tag =~ m{\A/}) {
			die "DASH manifest is not valid XML\n" unless @stack;
			pop @stack;
			next;
		}

		my $self_close = ($tag =~ s{\s*/\s*\z}{});
		my ($name, $attrstr) = split /\s+/, $tag, 2;
		die "DASH manifest is not valid XML\n" unless defined $name && $name ne '';
		$name =~ s/\A.*://s;

		my $el = {
			name     => $name,
			attrs    => _attrs($attrstr // ''),
			children => [],
			text     => '',
		};

		if (@stack) {
			push @{ $stack[-1]{children} }, $el;
		}
		else {
			die "DASH manifest is not valid XML\n" if $root;
			$root = $el;
		}
		push @stack, $el unless $self_close;
	}

	die "DASH manifest is not valid XML\n" if @stack || !$root;
	return $root;
}

sub _attrs {
	my $text = shift;
	my %attrs;

	while ($text =~ /([A-Za-z_][\w:.-]*)\s*=\s*(?:"([^"]*)"|'([^']*)')/g) {
		my $key = $1;
		$key =~ s/\A.*://s;
		$attrs{$key} = _unescape(defined $2 ? $2 : $3);
	}

	return \%attrs;
}

sub _unescape {
	my $text = shift // '';

	$text =~ s/&#(\d+);/chr($1)/ge;
	$text =~ s/&#x([0-9A-Fa-f]+);/chr(hex($1))/ge;
	$text =~ s/&lt;/</g;
	$text =~ s/&gt;/>/g;
	$text =~ s/&quot;/"/g;
	$text =~ s/&apos;/'/g;
	$text =~ s/&amp;/&/g;
	return $text;
}

sub _kids {
	my ($el, $name) = @_;
	return grep { $_->{name} eq $name } @{ $el->{children} || [] };
}

1;
