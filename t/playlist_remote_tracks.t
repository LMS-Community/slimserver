#!/usr/bin/perl

# Test for the tracks of a saved playlist with more remote tracks than the
# RemoteTrack cache can hold (Slim::Schema->objectForUrl, called with playlistId).
# Run from the server directory: perl t/playlist_remote_tracks.t
# No database: Slim::Schema, Slim::Schema::RemoteTrack and the M3U reader are
# the real modules, what they need from the server is replaced by stubs.

use strict;
use warnings;

use FindBin qw($Bin);
use File::Temp qw(tempfile);
use Test::More;

BEGIN { chdir "$Bin/.." or die "chdir: $!" }
use lib '.';
# bundled modules (Tie::Cache::LRU, IO::String) last, so the system Test::More is used
BEGIN { push @INC, 'CPAN' }

# number of remote tracks in the playlist, and the "maxPlaylistLength" setting
# the RemoteTrack cache is sized from
use constant TRACKS => $ENV{TEST_TRACKS} || 3500;
use constant LIMIT  => $ENV{TEST_LIMIT}  || 2500;
use constant HIGHMEM => $ENV{TEST_HIGHMEM} // 1;

# --- stubs for the server modules used on the way ---

my (%prefs, $playlistFile);
my $parses = 0;

BEGIN {
	no strict 'refs';

	*{'main::INFOLOG'}    = sub () { 0 };
	*{'main::DEBUGLOG'}   = sub () { 0 };
	*{'main::ISWINDOWS'}  = sub () { 0 };
	*{'main::SCANNER'}    = sub () { 0 };
	*{"main::$_"} = sub () { 0 } foreach qw(STATISTICS PERFMON ISMAC);

	# modules which need no more than to be there
	$INC{"Slim/$_.pm"} = 1 foreach qw(
		Formats Music/VirtualLibraries Player/ProtocolHandlers Schema/Debug
		Utils/SQLHelper Utils/Text Utils/Progress
	);
	$INC{"$_.pm"} = 1 foreach qw(DBIx/Class/Schema DBIx/Migration Path/Class);

	*{'DBIx::Class::Schema::find'} = sub { };

	$INC{'Slim/Utils/Log.pm'} = 1;
	package Slim::Utils::Log;
	sub import {
		my $caller = caller();
		*{$caller . '::logger'} = sub { bless {}, 'Slim::Utils::Log' };
		*{$caller . "::$_"} = sub { die "@_\n" } foreach qw(logBacktrace logError logWarning);
	}
	sub AUTOLOAD { 0 }

	$INC{'Slim/Utils/Prefs.pm'} = 1;
	package Slim::Utils::Prefs;
	sub import { *{caller() . '::preferences'} = sub { bless {}, 'Slim::Utils::Prefs' } }
	sub get { $prefs{$_[1]} }
	sub setChange { }

	$INC{'Slim/Utils/Strings.pm'} = 1;
	package Slim::Utils::Strings;
	sub import { *{caller() . '::string'} = sub { $_[0] } }

	$INC{'Slim/Utils/Cache.pm'} = 1;
	package Slim::Utils::Cache;
	sub new { bless {}, shift }
	sub get { }
	sub set { }

	$INC{'Slim/Utils/Unicode.pm'} = 1;
	package Slim::Utils::Unicode;
	sub encodingFromString { 'utf8' }
	sub stripBOM { $_[0] }
	sub utf8decode_guess { $_[0] }
	sub utf8off { $_[0] }

	$INC{'Slim/Utils/Misc.pm'} = 1;
	package Slim::Utils::Misc;
	sub import { *{caller() . '::safe_md5_hex'} = sub { $_[0] } }
	sub getAudioDirs { [] }
	sub fixPath { $_[0] }

	$INC{'Slim/Music/Info.pm'} = 1;
	package Slim::Music::Info;
	sub isRemoteURL { $_[0] =~ /^(?:test|http|mms):/ ? 1 : 0 }
	sub isVolatile  { 0 }
	sub isPlaylist  { 0 }
	sub isFileURL   { $_[0] =~ /^file:/ ? 1 : 0 }

	# the playlist's file is read by the real M3U reader
	$INC{'Slim/Formats/Playlists.pm'} = 1;
	package Slim::Formats::Playlists;
	sub parseList {
		my ($class, $url, $fh, $base, $type, $maxItems) = @_;
		$parses++;
		open $fh, '<', $playlistFile or die "$playlistFile: $!";
		return Slim::Formats::Playlists::M3U->read($fh, '', $url, $maxItems);
	}
}

use Slim::Schema;
use Slim::Schema::RemoteTrack;
use Slim::Formats::Playlists::M3U;
use Slim::Formats::Playlists::PLS;
use Slim::Formats::Playlists::ASX;

{
	no warnings qw(redefine once);

	# database lookups on this path: the playlist a playlist_track row belongs to
	*Slim::Schema::find = sub { $_[1] eq 'Playlist' ? bless({}, 'TestPlaylist') : undef };
	*Slim::Schema::_preCheckAttributes = sub { ($_[1]->{attributes}, undef) };
	*TestPlaylist::url = sub { 'file:///playlists/test.m3u' };

	# ... and whether a remote track is known to the library, which none is
	*Slim::Schema::rs = sub { bless {}, 'TestResultSet' };
	*Slim::Schema::lastTrackURL = sub { };
	*TestResultSet::single = sub { };
}

# what Slim::Schema::PlaylistTrack::inflate_result() does for every row
sub playlistTracks {
	$parses = 0;
	return map {
		Slim::Schema->objectForUrl({ url => $_, create => 1, readTags => 1, playlistId => 1 })
	} @_;
}

my @urls = map { "test://track/$_" } 1 .. TRACKS;

(my $fh, $playlistFile) = tempfile(UNLINK => 1);
print $fh "#EXTM3U\n";
print $fh "#EXTINF:" . (100 + $_) . ",<Artist $_> - <Album $_> - <Title $_>\ntest://track/$_\n" foreach 1 .. TRACKS;
close $fh;

%prefs = (dbhighmem => HIGHMEM, maxPlaylistLength => LIMIT);
Slim::Schema::RemoteTrack->init();

my $cacheSize = (tied %Slim::Schema::RemoteTrack::Cache)->max_size;
cmp_ok(TRACKS, '>', $cacheSize, TRACKS . " tracks in the file, the cache holds $cacheSize");

# the M3U reader stops at the limit it is given
open my $in, '<', $playlistFile or die;
is(scalar(Slim::Formats::Playlists::M3U->read($in, '', 'file:///x.m3u', 10)), 10, 'the M3U reader stops after the given number of items');

# loading the playlist instantiates its first maxPlaylistLength rows
my $rows = LIMIT < TRACKS ? LIMIT : TRACKS;
my @tracks = playlistTracks(@urls[0 .. $rows - 1]);

is_deeply([ map { $_->url } @tracks ], [ @urls[0 .. $rows - 1] ], "a track per row, in order ($rows rows)");

if ($rows <= $cacheSize) {
	is($parses, 1, 'the playlist file is parsed once');
	is_deeply([ map { $_->title } @tracks ], [ map { "Title $_" } 1 .. $rows ], '... and every track has the title from the file');
}
else {
	# without dbhighmem and a queue limit above the cache size: only the tracks the cache
	# can hold get their metadata from the file, each further one causes a short parse
	is($parses, 1 + $rows - $cacheSize, 'one parse, plus one per row beyond the cache');
	is_deeply([ map { $_->title } @tracks[0 .. $cacheSize - 1] ], [ map { "Title $_" } 1 .. $cacheSize ], '... the tracks the cache holds have the title from the file');
}

# the PLS and ASX readers stop at the limit they are given, too
# (the ASX 3.0 list repeats an entry and has an .nsc one among the first ten:
# the limit counts the items returned, not the entries read)
sub readerCount {
	my ($reader, $content, $url, $maxItems) = @_;
	my ($out, $file) = tempfile(UNLINK => 1);
	print $out $content;
	close $out;
	open my $in, "<", $file or die "$file: $!";
	return scalar($reader->read($in, "", $url, $maxItems));
}

my $n = 25;
my %lists = (
	PLS        => [ "Slim::Formats::Playlists::PLS", "test://x.pls", "[playlist]\n" . join("", map { "File$_=test://track/$_\nTitle$_=Title $_\n" } 1 .. $n) . "NumberOfEntries=$n\nVersion=2\n" ],
	"ASX 3.0"  => [ "Slim::Formats::Playlists::ASX", "test://x.asx", "<asx version=\"3.0\">\n" . join("", map { ("<entry><title>Title $_</title><ref href=\"http://host/track/$_\" /></entry>\n", ($_ == 3 ? ("<entry><ref href=\"http://host/track/3\" /></entry>\n", "<entry><ref href=\"http://host/stream.nsc\" /></entry>\n") : ())) } 1 .. $n) . "</asx>\n" ],
	"ASX 2.0"  => [ "Slim::Formats::Playlists::ASX", "test://x.asx", "[Reference]\n" . join("", map { "Ref$_=http://host/track/$_\n" } 1 .. $n) ],
	"ASX 1.0"  => [ "Slim::Formats::Playlists::ASX", "test://x.asx", join("", map { "test://track/$_\n" } 1 .. $n) ],
);

for my $name (sort keys %lists) {
	my ($reader, $url, $content) = @{ $lists{$name} };
	is(readerCount($reader, $content, $url), $n, "$name: without a limit the reader returns all $n items");
	is(readerCount($reader, $content, $url, 10), 10, "$name: the reader stops after the given number of items");
}

done_testing();
