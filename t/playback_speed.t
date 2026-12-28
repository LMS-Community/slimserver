#!/usr/bin/perl

# Tests for the playback speed control (mixer "speed"):
#  - Slim::Player::Client: speedChoices, validSpeed, speed() refusing changes the stream
#    can't do, and the speed reset on a new track (speedReset pref)
#  - Slim::Player::Song::canChangeSpeed: asks for a tempo-changing (V) transcoder, caches it
#  - Slim::Control::Commands::mixerCommand: tells the user when a speed change was refused
#  - convert.conf: which formats have a tempo-changing rule
# Run from the server directory: perl t/playback_speed.t
# No running server: the modules under test are the real ones, what they need
# from the rest of the server is replaced by stubs.

use strict;
use warnings;

use FindBin qw($Bin);
use Test::More;

BEGIN { chdir "$Bin/.." or die "chdir: $!" }
use lib '.';
BEGIN { push @INC, 'CPAN' }

# --- stubs for the server modules used on the way ---

our (%clientPrefs, @executed, @gototime, @showBriefly, $playlistTrack, $convertCalls, $convertResult);

BEGIN {
	no strict 'refs';

	*{"main::$_"} = sub () { 0 } foreach qw(INFOLOG DEBUGLOG ISWINDOWS ISMAC STATISTICS PERFMON WEBUI);
	# SCANNER: skip the Slim::Control::Request subscription in Client.pm
	*{'main::SCANNER'}     = sub () { 1 };
	*{'main::TRANSCODING'} = sub () { 0 };

	# modules which need no more than to be there (and answer any call with 0)
	foreach my $module (qw(
		Slim::Player::Sync Slim::Utils::Misc Slim::Utils::Network Slim::Utils::Strings
		Slim::Utils::Timers Slim::Player::StreamingController Slim::Schema
		Slim::Player::SongStreamController Slim::Player::CapabilitiesHelper Slim::Music::Info
		Slim::Utils::Alarm Slim::Utils::OSDetect Slim::Utils::Scanner::Local
	)) {
		(my $file = "$module.pm") =~ s{::}{/}g;
		$INC{$file} = 1;
		*{"${module}::import"}   = sub {};
		*{"${module}::AUTOLOAD"} = sub { 0 };
	}
	$INC{"JSON/XS.pm"} = 1;
	*{"JSON::XS::import"} = sub { *{caller() . '::encode_json'} = sub { '' } };
	*{'Slim::Music::Info::contentType'} = sub { 'flc' };

	$INC{'Slim/Utils/Log.pm'} = 1;
	package Slim::Utils::Log;
	sub import {
		my $caller = caller();
		*{$caller . '::logger'} = sub { bless {}, 'Slim::Utils::Log' };
		*{$caller . "::$_"} = sub { warn "@_\n" } foreach qw(logBacktrace logError logWarning);
	}
	sub AUTOLOAD { 0 }

	$INC{'Slim/Utils/Prefs.pm'} = 1;
	package Slim::Utils::Prefs;
	sub import { *{caller() . '::preferences'} = sub { bless {}, 'Slim::Utils::Prefs' } }
	sub client { my ($self, $client) = @_; bless { id => $client->id }, 'Slim::Utils::Prefs::Client' }
	sub AUTOLOAD { 0 }

	package Slim::Utils::Prefs::Client;
	sub get { $main::clientPrefs{$_[0]->{id}}->{$_[1]} }
	sub set { $main::clientPrefs{$_[0]->{id}}->{$_[1]} = $_[2] }

	package Slim::Player::Source;
	sub songTime           { 42 }
	sub playingSongDuration { 300 }
	sub gototime           { push @main::gototime, $_[1] }

	package Slim::Player::Playlist;
	sub track { $main::playlistTrack }

	package Slim::Player::TranscodingHelper;
	our $ignoreSpeed;
	sub getConvertCommand2 {
		my ($song, $type, $streamModes, $need, $want) = @_;
		$main::convertCalls++;
		$main::lastConvert = { type => $type, streamModes => $streamModes, need => $need, ignoreSpeed => $ignoreSpeed };
		return $main::convertResult;
	}
}

our $lastConvert;

require Slim::Player::Client;
require Slim::Player::Song;
require Slim::Control::Commands;

# --- test doubles ---

# a song as far as Client::speed() is concerned
package TestSong;
sub new { my ($class, %args) = @_; bless { duration => 300, canChangeSpeed => 1, %args }, $class }
sub duration       { $_[0]->{duration} }
sub canChangeSpeed { $_[0]->{canChangeSpeed} }
sub _canSeek       {}

package TestController;
sub new         { bless { song => undef, playing => 1 }, shift }
sub playingSong { $_[0]->{song} }
sub isPlaying   { $_[0]->{playing} }

# a player which can change speed (50..200%)
package TestClient;
our @ISA = ('Slim::Player::Client');
sub new {
	my $client = bless [], shift;
	$client->controller(TestController->new);
	$client->_pluginData({});
	return $client;
}
sub id          { 'test:player' }
sub maxSpeed    { 200 }
sub minSpeed    { 50 }
sub isSynced    { 0 }
sub string      { $_[1] }
sub execute     { push @main::executed, $_[1] }
sub showBriefly { push @main::showBriefly, $_[1] }

package TestRequest;
sub new         { my ($class, %args) = @_; bless { %args, results => {} }, $class }
sub isNotCommand { 0 }
sub client      { $_[0]->{client} }
sub getRequest  { $_[1] == 1 ? 'speed' : 'mixer' }
sub getParam    { $_[1] eq '_newvalue' ? $_[0]->{value} : undef }
sub addResult   { $_[0]->{results}->{$_[1]} = $_[2] }
sub setStatusDone {}

package main;

my $client = TestClient->new;
my $controller = $client->controller;

sub setSong { $controller->{song} = shift }

# --- Client: speed choices ---

subtest 'speedChoices' => sub {
	my $choices = Slim::Player::Client->speedChoices;
	is_deeply([ map { $_->{value} } @$choices ], [50, 75, 100, 110, 120, 130, 150, 175, 200], 'values');
	is($choices->[0]->{label}, '0.5x', 'label 0.5x');
	is($choices->[2]->{label}, '1.0x', 'label 1.0x');
	is($choices->[-1]->{label}, '2.0x', 'label 2.0x');
};

subtest 'validSpeed' => sub {
	is(Slim::Player::Client->validSpeed(100), 100, 'allowed value kept');
	is(Slim::Player::Client->validSpeed(145), 150, 'nearest');
	is(Slim::Player::Client->validSpeed(140), 130, 'tie: lower one');
	is(Slim::Player::Client->validSpeed(140, 'up'), 150, 'next up');
	is(Slim::Player::Client->validSpeed(140, 'down'), 130, 'next down');
	is(Slim::Player::Client->validSpeed(500), 200, 'above range');
	is(Slim::Player::Client->validSpeed(500, 'up'), 200, 'above range, up');
	is(Slim::Player::Client->validSpeed(10, 'down'), 50, 'below range, down');
	is(Slim::Player::Client->validSpeed('abc'), 100, 'garbage gives 1x');
	is(Slim::Player::Client->validSpeed(undef), 100, 'undef gives 1x');
};

# --- Client: speed() refuses what the stream can't do ---

subtest 'speed() with a supported track' => sub {
	setSong(TestSong->new);
	is($client->speed(150), 150, 'speed up');
	is($client->speed(75), 75, 'slow down');
	is($client->speed(145), 150, 'snapped to an allowed speed');
	is($client->speed(), 150, 'getter returns the pref');
};

subtest 'speed() with a live stream (no duration)' => sub {
	setSong(TestSong->new(duration => 0));
	is($client->speed(150), 100, 'speed up refused');
	is($client->speed(75), 75, 'slow down allowed');
};

subtest 'speed() with a format without tempo rule (eg. wav)' => sub {
	setSong(TestSong->new(canChangeSpeed => 0));
	is($client->speed(150), 100, 'speed up refused');
	is($client->speed(75), 100, 'slow down refused');
	is($client->speed(100), 100, '1x fine');
};

subtest 'speed() without a playing song' => sub {
	setSong(undef);
	is($client->speed(150), 150, 'nothing to check against, accepted');
};

# --- Client: reset to 1x on a new track ---

subtest 'speed reset on new song' => sub {
	my $request = bless {}, 'TestResetRequest';
	{ no strict 'refs'; *{'TestResetRequest::client'} = sub { $client } }

	my $newsong = sub {
		my $song = shift;
		setSong($song);
		@executed = ();
		Slim::Player::Client::_speedResetOnNewSong($request);
		return [ @executed ];
	};

	my ($song1, $song2, $song3, $song4) = map { TestSong->new } 1..4;
	$clientPrefs{'test:player'}->{speed} = 150;

	$clientPrefs{'test:player'}->{speedReset} = 0;
	is_deeply($newsong->($song1), [], 'policy off: no reset');

	$clientPrefs{'test:player'}->{speedReset} = 1;
	is_deeply($newsong->($song1), [], 'same song again (eg. seek): no reset');
	is_deeply($newsong->($song2), [['mixer', 'speed', 100]], 'new track: reset through the mixer command (UI gets notified)');

	$clientPrefs{'test:player'}->{speed} = 100;
	is_deeply($newsong->($song3), [], 'already at 1x: nothing to do');

	$clientPrefs{'test:player'}->{speed} = 150;
	$clientPrefs{'test:player'}->{speedReset} = 2;
	$playlistTrack = bless { albumid => 7 }, 'TestTrack';
	{ no strict 'refs'; *{'TestTrack::albumid'} = sub { $_[0]->{albumid} } }
	$newsong->($song4);    # remember the album
	is_deeply($newsong->($song1), [], 'album policy, same album: no reset');
	$playlistTrack = bless { albumid => 8 }, 'TestTrack';
	is_deeply($newsong->($song2), [['mixer', 'speed', 100]], 'album policy, new album: reset');
};

# --- Song::canChangeSpeed ---

subtest 'Song::canChangeSpeed' => sub {
	my $handler = bless {}, 'TestHandler';
	{
		no strict 'refs';
		*{'TestHandler::isRemote'} = sub { $_[0]->{remote} };
	}

	my $song = bless [], 'Slim::Player::Song';
	$song->_currentTrackHandler($handler);
	$song->_currentTrack(bless {}, 'TestTrack');

	$convertCalls  = 0;
	$convertResult = { command => 'sox' };
	is($song->canChangeSpeed, 1, 'tempo transcoder found');
	is_deeply($lastConvert->{need}, ['V'], 'asks for a V (tempo) rule');
	is_deeply($lastConvert->{streamModes}, ['I', 'F'], 'local file: stdin or file');
	ok($lastConvert->{ignoreSpeed}, 'ignores the current speed pref while probing');
	ok(!$Slim::Player::TranscodingHelper::ignoreSpeed, 'ignoreSpeed restored');

	$convertResult = undef;
	is($song->canChangeSpeed, 1, 'answer is cached');
	is($convertCalls, 1, 'transcoding rules checked only once');

	my $wav = bless [], 'Slim::Player::Song';
	$wav->_currentTrackHandler($handler);
	$wav->_currentTrack(bless {}, 'TestTrack');
	is($wav->canChangeSpeed, 0, 'no tempo transcoder');

	my $remote = bless [], 'Slim::Player::Song';
	$remote->_currentTrackHandler(bless { remote => 1 }, 'TestHandler');
	$remote->_currentTrack(bless {}, 'TestTrack');
	$convertResult = { command => 'sox' };
	$remote->canChangeSpeed;
	is_deeply($lastConvert->{streamModes}, ['R'], 'remote stream: R');
};

# --- Commands::mixerCommand ---

subtest 'mixer speed command' => sub {
	my $mixer = sub {
		my ($value, $song) = @_;
		setSong($song);
		@gototime = @showBriefly = ();
		my $request = TestRequest->new(client => $client, value => $value);
		Slim::Control::Commands::mixerCommand($request);
		return $request->{results};
	};

	$clientPrefs{'test:player'}->{speed} = 100;
	my $results = $mixer->(150, TestSong->new);
	is($clientPrefs{'test:player'}->{speed}, 150, 'speed set');
	ok(!exists $results->{text}, 'no message');
	is_deeply(\@gototime, [42], 'track reopened at the current position');

	$results = $mixer->(200, TestSong->new(canChangeSpeed => 0));
	is($clientPrefs{'test:player'}->{speed}, 100, 'unsupported format: stays at 1x');
	is($results->{text}, 'SPEED_NOT_SUPPORTED', 'unsupported format: message returned');
	is(scalar @showBriefly, 1, 'unsupported format: message on the player');

	$results = $mixer->(150, TestSong->new(duration => 0));
	is($results->{text}, 'SPEED_NOT_SUPPORTED', 'live stream: message returned');

	$results = $mixer->(100, TestSong->new(canChangeSpeed => 0));
	ok(!exists $results->{text}, 'asking for 1x: no message');

	$clientPrefs{'test:player'}->{speed} = 100;
	$results = $mixer->('+10', TestSong->new);
	is($clientPrefs{'test:player'}->{speed}, 110, 'relative change goes to the next allowed speed');
};

# --- convert.conf ---

subtest 'convert.conf tempo (V) rules' => sub {
	open(my $fh, '<', 'convert.conf') or return fail("convert.conf: $!");
	my ($rule, %tempo);
	while (<$fh>) {
		if (/^(\S+)\s+(\S+)\s+\S+\s+\S+/ && !/^#/) {
			$rule = $1;
		}
		elsif ($rule && /^\s*#.*\bV:\{SPEED=/) {
			$tempo{$rule} = 1;
		}
	}
	close $fh;

	ok($tempo{$_}, "$_ can change speed") foreach qw(flc mp3 aac mp4);
	ok(!$tempo{$_}, "$_ can't change speed") foreach qw(wav aif mpc);
};

done_testing();
