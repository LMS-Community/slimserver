#!/usr/bin/perl

# Test the elapsed time reported by a player after a seek or resume.
# Run from the server directory: perl t/player_elapsed_time.t

use strict;
use warnings;

use FindBin qw($Bin);
use Test::More;

BEGIN { chdir "$Bin/.." or die "chdir: $!" }
use lib '.';

BEGIN {
	no strict 'refs';

	*{"main::$_"} = sub () { 0 } foreach qw(DEBUGLOG INFOLOG SB1SLIMP3SYNC);

	$INC{"Slim/$_.pm"} = 1 foreach qw(
		Networking/Select Utils/Misc Utils/Network Utils/Strings Utils/Unicode
		Formats/Playlists Player/Player Player/ProtocolHandlers Player/Protocols/HTTP
		Player/Squeezebox Utils/Log Utils/Prefs Utils/Errno
	);
	*{'Slim::Utils::Strings::import'} = sub { };
	*{'Slim::Utils::Errno::import'} = sub { *{caller() . '::EWOULDBLOCK'} = sub () { 0 } };
	*{'Slim::Utils::Log::import'} = sub { *{caller() . '::logger'} = sub { } };
	*{'Slim::Utils::Prefs::import'} = sub { *{caller() . '::preferences'} = sub { bless {}, 'Prefs' } };
	*{'Prefs::setChange'} = sub { };
	*{'Prefs::setValidate'} = sub { };
	*{'Slim::Player::Squeezebox::isStopped'} = sub { 0 };
}

use Slim::Networking::Slimproto;
use Slim::Player::Squeezebox2;

my $now = 100;
local *Time::HiRes::time = sub { $now };

@Player::ISA = qw(Slim::Player::Squeezebox2);
sub Player::id                   { 'player' }
sub Player::reportsTrackStart    { 1 }
sub Player::trackJiffiesEpoch    { }
sub Player::bufferSize           { }
sub Player::outputBufferFullness { }
sub Player::needsWeightedPlayPoint { 0 }
sub Player::statHandler          { }
my $paused = 0;
sub Player::isPaused             { $paused }
sub Player::isPlaying            { !$paused }
sub Player::disconnected         { 0 }
sub Player::jiffiesToTimestamp   { $_[1] / 1000 }

my $client = bless {}, 'Player';
$Slim::Networking::Slimproto::heartbeat{$client->id} = $now;

sub statusPacket {
	my ($event, $ms) = @_;
	my $data = pack('a4x21Nx8Nx2Nx6', $event, $now * 1000, int($ms / 1000), $ms);
	Slim::Networking::Slimproto::_stat_handler($client, \$data);
}

# The previous stream can still report its position after stop.
statusPacket('STMt', 53700);
Slim::Networking::Slimproto::stop($client);
is($client->songElapsedSeconds(), 0, 'seek: ignore the last position');
statusPacket('STMc', 53900);
is($client->songElapsedSeconds(), 0, 'seek: ignore a late status from the old stream');
statusPacket('STMs', 125);
is($client->songElapsedSeconds(), 0.125, 'seek: use the new track position');

# Some players reset the clock on connect without sending STMs.
Slim::Networking::Slimproto::stop($client);
statusPacket('STMc', 0);
statusPacket('STMt', 1500);
is($client->songElapsedSeconds(), 1.5, 'seek: the clock advances without a track start');

# No new status has arrived when the player resumes.
$paused = 1;
statusPacket('STMp', 4250);
$now += 10;
$paused = 0;
is($client->songElapsedSeconds(), 4.25, 'resume: exclude the time spent paused');
statusPacket('STMt', 4500);
$now += 1;
is($client->songElapsedSeconds(), 5.5, 'resume: extrapolate from the next playing status');

done_testing();
