#!/usr/bin/perl

# Tests for tracks in a cue sheet when the audio format class can't find the position
# of a track (Audio::Scan returns -1), or finds one outside of the track.
# Run from the server directory: perl t/cue_invalid_offsets.t

use strict;
use warnings;

use FindBin qw($Bin);
use Test::More;

BEGIN { chdir "$Bin/.." or die "chdir: $!" }
use lib '.';

my (%frames, @errors);

BEGIN {
	no strict 'refs';

	*{'main::DEBUGLOG'}  = sub () { 0 };
	*{'main::INFOLOG'}   = sub () { 0 };
	*{'main::ISWINDOWS'} = sub () { 0 };

	$INC{"$_.pm"} = 1 for qw(
		File/Slurp IO/String
		Slim/Formats Slim/Formats/Playlists/Base Slim/Music/Info Slim/Player/Source
		Slim/Utils/Log Slim/Utils/Misc Slim/Utils/Prefs Slim/Utils/Unicode
	);

	*{'Slim::Utils::Log::import'} = sub { *{caller() . '::logger'} = sub { bless {}, 'Slim::Utils::Log' } };
	*{'Slim::Utils::Log::is_debug'} = *{'Slim::Utils::Log::is_info'} = sub { 0 };
	*{'Slim::Utils::Log::error'} = sub { push @errors, $_[1] };
	*{'Slim::Utils::Prefs::import'} = sub { *{caller() . '::preferences'} = sub { {} } };

	@{'Slim::Formats::Playlists::Base::ISA'} = ();
	*{'Slim::Formats::Playlists::Base::read'} = sub {};
	*{'Slim::Music::Info::isFragment'}   = sub { $_[0] =~ /#([\d.]+)-([\d.]+)$/ };
	*{'Slim::Utils::Misc::pathFromFileURL'} = sub { $0 };

	*{'Slim::Formats::classForFormat'}       = sub { 'TestFormat' };
	*{'Slim::Formats::loadTagFormatForType'} = sub { 1 };

	# positions by time
	*{'TestFormat::findFrameBoundaries'} = sub { $frames{ $_[3] } };
}

use Slim::Formats::Playlists::CUE;
use Slim::Player::Protocols::File;

# a file of 1000 seconds, 100 bytes per second - tracks don't start exactly where you'd expect them
sub scan {
	my ($start, $end) = @_;
	my %track = (
		URI => "file:///x.flac#$start-$end", FILENAME => 'file:///x.flac', CONTENT_TYPE => 'flc',
		SIZE => 100_000, SECS => 1000, OFFSET => 0, END => $end,
	);
	@errors = ();
	Slim::Formats::Playlists::CUE->processAnchor(\%track);
	return [ @track{qw(OFFSET SIZE)} ];
}

%frames = (100 => 10_010, 200 => 20_020);
is_deeply(scan(100, 200), [ 10_010, 10_010 ], 'positions found: use them');
is(scalar @errors, 0, '... without an error');

%frames = (100 => -1, 200 => 20_020);
is_deeply(scan(100, 200), [ 10_000, 10_020 ], 'start not found: estimated');
is(scalar @errors, 1, '... with an error');

%frames = (100 => 10_010, 200 => -1);
is_deeply(scan(100, 200), [ 10_010, 9_990 ], 'end not found: estimated');
is(scan(200, 300)->[0], 20_000, '... and the next track starts where this one ends');

%frames = (100 => 10_010, 200 => 500);
is_deeply(scan(100, 200), [ 10_010, 9_990 ], 'end is before the start: estimated');

%frames = (100 => 30_000, 200 => -1);
is_deeply(scan(100, 200), [ 30_000, 10_000 ], 'estimated end is before the start: use the duration');

%frames = (100 => 95_000, 200 => -1);
is_deeply(scan(100, 200), [ 95_000, 5_000 ], 'estimated end is beyond the end of the file: stop there');

%frames = (900 => 90_010);
is_deeply(scan(900, 1000), [ 90_010, 9_990 ], 'the last track extends to the end of the file');

# seeking
{
	package TestSong;
	sub new { my $class = shift; bless {@_}, $class }
	sub AUTOLOAD { our $AUTOLOAD; my ($name) = $AUTOLOAD =~ /(\w+)$/; $_[0]->{$name} }
}

sub seekTo {
	my ($time, $url, $offset) = @_;
	my $song = TestSong->new(offset => $offset, totalbytes => 10_000, duration => 100, blockalign => 1, currentTrack => TestSong->new(url => $url));
	@errors = ();
	return Slim::Player::Protocols::File::_timeToOffset(undef, 'flc', $song, $time);
}

my $cue = 'file:///x.flac#100-200';

%frames = (150 => 15_020);
is(seekTo(50, $cue, 10_010), 15_020, 'seek in a cue sheet track');
is(scalar @errors, 0, '... without an error');

for my $invalid (-1, 500, 90_000) {
	%frames = (150 => $invalid);
	is(seekTo(50, $cue, 10_010), 15_010, "seek in a cue sheet track, invalid position $invalid: estimated");
	is(scalar @errors, 1, '... with an error');
}

%frames = (50 => -1);
is(seekTo(50, 'file:///x.flac', 0), 0, 'seek in a regular file: not changed');

done_testing();
