use strict;
use warnings;

use File::Temp qw(tempdir);
use FindBin qw($Bin);
use Test::More;
use lib "$Bin/..";

use constant {
	ISWINDOWS => ($^O eq 'MSWin32'), ISMAC => ($^O eq 'darwin'),
	map { $_ => 0 } qw(DEBUGLOG INFOLOG SCANNER RESIZER PERFMON STATISTICS WEBUI
		LOCALFILE TRANSCODING SB1SLIMP3SYNC NOBROWSECACHE HAS_AIO)
};

use Slim::bootstrap;

local $ENV{HOME} = tempdir(CLEANUP => 1);
local @ARGV = ("--prefsdir=$ENV{HOME}/prefs");
Slim::Utils::OSDetect::init("$Bin/..");
Slim::bootstrap->loadModules();

require Slim::Utils::Prefs;
require Slim::Utils::Misc;
require Slim::Control::Request;
require Slim::Player::SqueezePlay;
Slim::Utils::Prefs::preferences('server')->readonly();
Slim::Control::Request::init();

my $player = Slim::Player::SqueezePlay->new('02:00:00:00:00:01');
$player->initPrefs();

sub check_mute {
	my ($expected, $when) = @_;
	is(Slim::Control::Request::executeRequest($player, [qw(mixer muting ?)])
		->getResult('_muting'), $expected, "mixer muting $when");
	is(Slim::Control::Request::executeRequest($player, [qw(playerpref mute ?)])
		->getResult('_p2'), $expected, "playerpref mute $when");
}

check_mute(0, 'on first registration');
Slim::Control::Request::executeRequest($player, [qw(mixer muting 0)]);
check_mute(0, 'after an explicit unmute');

Slim::Utils::Prefs::preferences('server')->client($player)->set('mute', 1);
$player->initPrefs();
check_mute(1, 'after reinitializing a muted player');

done_testing();
