#!/usr/bin/perl

# Test for the folder cache of the contributor picture scan.
# Run from the server directory: perl t/contributor_picture_scan.t
# The scanner and Slim::Utils::Unicode are the real modules, run against an
# in-memory database; what else they need from the server is replaced by stubs.

use strict;
use warnings;

use FindBin qw($Bin);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use Test::More;

BEGIN { chdir "$Bin/.." or die "chdir: $!" }
use lib '.';
BEGIN { push @INC, 'CPAN' }

use DBI;

my ($dbh, $artFolder, %lateFiles);

BEGIN {
	no strict 'refs';

	*{'main::INFOLOG'}  = sub () { 0 };
	*{'main::SCANNER'}  = sub () { 1 };
	*{"main::$_"} = sub () { 0 } foreach qw(DEBUGLOG ISWINDOWS ISMAC);

	$INC{"Slim/$_.pm"} = 1 foreach qw(Music/Import Utils/Text Utils/Scanner/Local);

	package Slim::Utils::OSDetect;
	sub getOS { __PACKAGE__ }
	sub localeDetails { ('utf8', 'utf8') }

	$INC{'Slim/Utils/Log.pm'} = 1;
	package Slim::Utils::Log;
	sub import { *{caller() . '::logger'} = sub { bless {}, 'Slim::Utils::Log' } }
	sub AUTOLOAD { 0 }

	$INC{'Slim/Utils/Prefs.pm'} = 1;
	package Slim::Utils::Prefs;
	sub import { *{caller() . '::preferences'} = sub { bless {}, 'Slim::Utils::Prefs' } }
	sub get { $_[1] eq 'artfolder' ? $artFolder : undef }

	$INC{'Slim/Utils/Misc.pm'} = 1;
	package Slim::Utils::Misc;
	sub getAudioDirs { [] }
	sub uniq { my %seen; grep { !$seen{$_}++ } @_ }
	sub cleanupFilename { $_[0] }
	sub pathFromFileURL { substr($_[0], length 'file://') }
	sub fileURLFromPath { "file://$_[0]" }

	package Slim::Utils::Text;
	sub ignorePunct { $_[0] }

	package Slim::Music::Import;
	sub endImporter { }

	package Slim::Music::Artwork;
	sub generateImageId { $_[1]->{url} }

	package Slim::Utils::Progress;
	sub new { bless {}, shift }
	sub final { }
	# called once per artist: lets us add files while the scan is running
	sub update {
		my $file = delete $lateFiles{$_[1]} or return;
		open my $fh, '>', $file or die "$file: $!";
	}

	package Slim::Schema;
	sub dbh { $dbh }
	sub forceCommit { }

	package Slim::Schema::Contributor;
	sub typeToRole { 1 }
	sub activeContributorRoles { 'ARTIST' }
}

use Slim::Utils::Unicode;
use Slim::Music::ContributorPictureScan;

my $root = tempdir(CLEANUP => 1);
$artFolder = "$root/portraits";
my $albumFolder = "$root/music/Some Band/Album";
make_path($artFolder, $albumFolder);

# upper case and decomposed (as returned by macOS): "BJO<combining diaeresis>RK.JPG"
my $decomposed = "BJO\xcc\x88RK.JPG";
foreach ("$artFolder/$decomposed", "$root/music/Some Band/Artist.png") {
	open my $fh, '>', $_ or die "$_: $!";
}

$dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1 });
$dbh->do($_) foreach (
	'CREATE TABLE contributors (id INTEGER PRIMARY KEY, name TEXT, portrait TEXT, portraitid TEXT)',
	'CREATE TABLE contributor_album (contributor INTEGER, role INTEGER)',
	'CREATE TABLE contributor_track (contributor INTEGER, track INTEGER, role INTEGER)',
	'CREATE TABLE tracks (id INTEGER PRIMARY KEY, album INTEGER, url TEXT)',
	"INSERT INTO contributors (id, name) VALUES (1, 'Bj\xc3\xb6rk'), (2, 'Latecomer'), (3, 'Some Band')",
	'INSERT INTO contributor_track VALUES (3, 1, 1)',
);
$dbh->do('INSERT INTO tracks VALUES (1, 1, ?)', undef, "file://$albumFolder/track.flac");

# added after the artwork folder has been read for the first artist
$lateFiles{Latecomer} = "$artFolder/Latecomer.jpg";

Slim::Music::ContributorPictureScan->startArtworkScan();

my %portraits = map { @$_ } @{ $dbh->selectall_arrayref('SELECT id, portrait FROM contributors') };

is($portraits{1}, "file://$artFolder/$decomposed", 'name matched ignoring case and Unicode composition');
is($portraits{2}, undef, 'folder is not read a second time');
is($portraits{3}, "file://$root/music/Some Band/Artist.png", 'picture found above the album folder');

done_testing();
