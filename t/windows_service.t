use strict;
use warnings;

use Test::More;
use File::Spec;
use lib '.';

BEGIN {
	package Slim::Utils::OS::Win32;
	sub name { 'win' }
	$INC{'Slim/Utils/OS/Win32.pm'} = __FILE__;

	package Win32::Daemon;
	use Exporter 'import';
	our @EXPORT = qw(SERVICE_STOPPED SERVICE_START_PENDING SERVICE_STOP_PENDING
		SERVICE_RUNNING SERVICE_CONTINUE_PENDING SERVICE_PAUSE_PENDING SERVICE_PAUSED);
	use constant {
		SERVICE_STOPPED => 1, SERVICE_START_PENDING => 2, SERVICE_STOP_PENDING => 3,
		SERVICE_RUNNING => 4, SERVICE_CONTINUE_PENDING => 5,
		SERVICE_PAUSE_PENDING => 6, SERVICE_PAUSED => 7,
	};
	$INC{'Win32/Daemon.pm'} = __FILE__;

	package Slim::Utils::Log;
	$INC{'Slim/Utils/Log.pm'} = __FILE__;
	sub logger { bless {}, 'TestLogger' }
}

package TestLogger;
sub is_info { 1 }
sub info { }
sub error { push @main::errors, $_[1] }

package main;
use constant INFOLOG => 1;
use constant SCANNER => 0;
use constant ISWINDOWS => 1;
our ($daemon, @errors, @events);
my (@states, $state, $controls, $ready, $cleaned, $startResult);
my $exitErrorsChild = @ARGV && $ARGV[0] eq '--exit-with-errors';
my $exitChild = $exitErrorsChild || (@ARGV && $ARGV[0] eq '--exit-in-init');
my $realExitChild = @ARGV && $ARGV[0] eq '--exit-with-real-logging';

END {
	if ($exitChild || $realExitChild) {
		my $status = $?;
		untie *STDERR if $realExitChild;
		print "EXIT_EVENTS=" . join(',', @events) . ";CLEANED=$cleaned;ERRORS=" . join(',', @errors) . "\n";
		$? = $status;
	}
}

sub Win32::Daemon::AcceptedControls {
	$controls = $_[0] if @_;
	return $controls;
}
sub Win32::Daemon::StartService {
	push @events, 'connect';
	is($controls, 0, 'controls are disabled during initialization');
	return $startResult;
}
sub Win32::Daemon::State {
	if (@_) {
		my ($new, $hint) = @_;
		if (ref $new) {
			push @events, "error:$new->{error}";
			$state = $new->{state};
		}
		else {
			$state = $new;
			ok($ready, 'running is only reported after init') if $state == 4;
			is($hint, 180_000, 'startup gets a service-specific wait hint') if $state == 2;
			push @events, "state:$state";
		}
	}
	elsif (@states) {
		$state = shift @states;
	}
	return $state;
}
sub Win32::Daemon::StopService { push @events, 'disconnect' }
sub idle {
	ok($ready, 'idle is not called before initialization');
	return 1;
}
sub cleanup { $cleaned++ }
sub Slim::bootstrap::theEND { push @events, 'bootstrap-end' }

sub registerServerEnd {
	open my $entry, '<', 'slimserver.pl' or die $!;
	my $entrySource = do { local $/; <$entry> };
	close $entry;
	my ($end) = $entrySource =~ /(sub END \{.*?\n\})/s;
	die 'server END block not found' unless $end;
	eval $end;
	die $@ if $@;
}

require Slim::Utils::OS::Win64;

sub resetService {
	@events = @errors = ();
	@states = (0, 2, 2);
	$state = $ready = $cleaned = 0;
	$controls = 7;
	$daemon = $startResult = 1;
	return bless { osDetails => {} }, 'Slim::Utils::OS::Win64';
}

if ($exitChild) {
	Test::More->builder->no_ending(1);
	registerServerEnd();
	resetService()->runService(sub {
		if ($exitErrorsChild) {
			no warnings 'redefine';
			*TestLogger::error = sub { die "diagnostic failure\n" };
			*cleanup = sub { $cleaned++; die "cleanup failure\n" };
			$SIG{__WARN__} = sub { die "warning failure\n" };
		}
		exit 7;
	});
}
if ($realExitChild) {
	Test::More->builder->no_ending(1);
	unshift @INC, 'CPAN';
	require Log::Log4perl;
	Log::Log4perl->init({
		'log4perl.rootLogger' => 'INFO, screen',
		'log4perl.appender.screen' => 'Log::Log4perl::Appender::Screen',
		'log4perl.appender.screen.stderr' => 0,
		'log4perl.appender.screen.layout' => 'Log::Log4perl::Layout::SimpleLayout',
	});
	{
		no warnings qw(redefine once);
		*Slim::Utils::Log::logger = sub { Log::Log4perl->get_logger($_[0]) };
		*cleanup = sub { Slim::Utils::Log::logger('server'); $cleaned++ };
		*Slim::bootstrap::theEND = sub { push @events, 'bootstrap-end' };
	}
	open my $logging, '<', File::Spec->catfile('Slim', 'Utils', 'Log.pm') or die $!;
	my $logSource = do { local $/; <$logging> };
	close $logging;
	my ($trapper) = $logSource =~ /(package Slim::Utils::Log::Trapper;.*?\n1;)/s;
	die 'STDERR trapper not found' unless $trapper;
	eval $trapper;
	die $@ if $@;
	registerServerEnd();
	resetService()->runService(sub {
		tie *STDERR, 'Slim::Utils::Log::Trapper';
		$SIG{__WARN__} = sub { print STDERR $_[0] };
		exit 7;
	});
}
if (@ARGV && $ARGV[0] eq '--restart-service') {
	Test::More->builder->no_ending(1);
	my $service = resetService();
	$service->{osDetails}->{runningAsService} = 1;
	$service->restartServer();
}

my $os = resetService();
$os->runService(sub {
	is_deeply(\@events, ['connect', 'state:2'], 'dispatcher is connected before initialization');
	is($controls, 0, 'initialization does not accept stop/pause/continue');
	$ready = 1;
});
is_deeply(\@events, ['connect', 'state:2', 'state:4', 'disconnect'], 'normal startup lifecycle');
is($controls, 7, 'original accepted controls restored after initialization');
ok($os->{osDetails}->{runningAsService}, 'restart enabled after successful initialization');

$os = resetService();
$os->runService(sub {
	$ready = 1;
	@states = (2, 6, 5, 3, 1);
});
is_deeply(\@events, ['connect', 'state:2', 'state:4', 'state:7', 'state:4', 'state:1', 'disconnect'],
	'pause, continue and stop retain their transitions');

$os = resetService();
eval { $os->runService(sub { die "test init failure\n" }) };
is($@, "test init failure\n", 'fatal initialization exception is preserved');
is($cleaned, 1, 'partial server resources are cleaned up');
is_deeply(\@errors, ["Windows service initialization failed: test init failure\n"], 'failure is logged');
is_deeply(\@events, ['connect', 'state:2', 'error:1', 'disconnect'], 'failure reports stopped/error, never running');
ok(!$os->{osDetails}->{runningAsService}, 'failure does not enable restart as a running service');

$os = resetService();
@states = (1, 1);
eval { $os->runService(sub { fail('must not initialize without dispatcher') }) };
like($@, qr/did not enter start-pending/, 'dispatcher connection failure is explicit');
is_deeply(\@events, ['connect', 'disconnect'], 'failed dispatcher is closed');
is_deeply(\@errors, ['Windows service dispatcher did not enter start-pending'], 'dispatcher connection failure is logged');

$os = resetService();
$startResult = 0;
eval { $os->runService(sub { fail('must not initialize if thread creation failed') }) };
is($@, "Can't start Windows service dispatcher\n", 'thread creation failure does not invent a native error');
is_deeply(\@errors, ["Can't start Windows service dispatcher"], 'thread creation failure is logged');

$os = resetService();
$daemon = 0;
$os->runService(sub { fail('foreground must not use service initialization') });
is_deeply(\@events, [], 'foreground does not connect to SCM');
open my $restart, '-|', $^X, __FILE__, '--restart-service' or die $!;
my $restartOutput = do { local $/; <$restart> };
close $restart;
is($? >> 8, 42, 'running service restart exits with status 42');

open my $child, '-|', $^X, __FILE__, '--exit-in-init' or die $!;
my $exitOutput = do { local $/; <$child> };
close $child;
is($? >> 8, 7, 'explicit initialization exit code is preserved');
like($exitOutput, qr/EXIT_EVENTS=connect,state:2,error:1,disconnect,bootstrap-end;CLEANED=1;/,
	'explicit exit cleans partial resources and reports stopped/error');
like($exitOutput, qr/initialization exited before completion/, 'explicit exit is logged');

open my $realExit, '-|', $^X, __FILE__, '--exit-with-real-logging' or die $!;
my $realExitOutput = do { local $/; <$realExit> };
close $realExit;
is($? >> 8, 7, 'late exit preserves status with real Log4perl and STDERR trapping');
like($realExitOutput, qr/EXIT_EVENTS=connect,state:2,error:1,disconnect,bootstrap-end;CLEANED=1;/,
	'main END cleans and reports failure before logging teardown');
like($realExitOutput, qr/initialization exited before completion/, 'late exit diagnostic reaches real logger');

open my $exitErrors, '-|', $^X, __FILE__, '--exit-with-errors' or die $!;
my $exitErrorsOutput = do { local $/; <$exitErrors> };
close $exitErrors;
is($? >> 8, 7, 'diagnostic and cleanup exceptions do not replace initialization exit status');
like($exitErrorsOutput, qr/EXIT_EVENTS=connect,state:2,error:1,disconnect,bootstrap-end;CLEANED=1;/,
	'diagnostic and cleanup exceptions do not prevent SCM failure reporting');

# Execute main's orchestration without loading the server or platform dependencies.
open my $source, '<', 'slimserver.pl' or die $!;
my $script = do { local $/; <$source> };
close $source;
my ($main) = $script =~ /(sub main \{.*?\n\})/s;
ok($main, 'found server entry point');
$main =~ s/sub main/sub testMain/;
$main =~ s/\bISWINDOWS\b/\$testWindows/g;
our $testWindows;
{
	no warnings qw(redefine once);
	*initOptions = sub { push @events, 'options' };
	*init = sub { push @events, 'init' };
	*idle = sub { push @events, 'idle'; 1 };
	*stopServer = sub { push @events, 'cleanup' };
	*Slim::Utils::OSDetect::getOS = sub { bless {}, 'TestOS' };
}
{
	package TestOS;
	sub runService {
		push @main::events, 'service';
		$_[1]->();
	}
}
eval $main;
die $@ if $@;
for my $case ([1, 1], [1, 0], [0, 1], [0, 0]) {
	($testWindows, $daemon) = @$case;
	@events = ();
	testMain();
	my @expected = $testWindows && $daemon
		? qw(options service init cleanup)
		: qw(options init idle cleanup);
	is_deeply(\@events, \@expected, "entry point Windows=$testWindows daemon=$daemon");
}

done_testing();
