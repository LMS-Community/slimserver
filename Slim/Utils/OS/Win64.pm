package Slim::Utils::OS::Win64;

# Logitech Media Server Copyright 2001-2024 Logitech.
# Lyrion Music Server Copyright 2024 Lyrion Community.
# This program is free software; you can redistribute it and/or
# modify it under the terms of the GNU General Public License,
# version 2.

use strict;

use File::Spec::Functions qw(catdir);
use FindBin qw($Bin);
use IO::Socket::IP;
use Time::HiRes qw(time sleep);
use Win32::Daemon;

use base qw(Slim::Utils::OS::Win32);

use constant RESTART_STATUS => 42;

# Make sure we use the ipv4 stack in LWP::UserAgent
# https://github.com/libwww-perl/libwww-perl/issues/345
@LWP::Protocol::http::EXTRA_SOCK_OPTS = ( Family => AF_INET );

my $log;
my $initializingService;

sub initDetails {
	my $class = shift;

	$class->SUPER::initDetails();

	if ($ENV{PROCESSOR_IDENTIFIER} && $ENV{PROCESSOR_IDENTIFIER} =~ /ARM/i) {
		$class->{osDetails}->{osArch} = 'ARM64';
	}

	$class->{osDetails}->{osName} = $class->{osDetails}->{osName} . ' (64-bit)';

	return $class->{osDetails};
}

sub initSearchPath {
	my $class = shift;

	$class->SUPER::initSearchPath(@_);

	# let 64 bit version access 32 bit binaries
	my $binArch = $class->{osDetails}->{binArch};
	$binArch =~ s/-x64-/-x86-/;
	Slim::Utils::Misc::addFindBinPaths(catdir($_[0] || $class->dirsFor('Bin'), $binArch));
}

sub runService { if ($main::daemon) {
	my ($class, $init) = @_;

	require Slim::Utils::Log;

	$log ||= Slim::Utils::Log::logger('server');
	my $controls = Win32::Daemon::AcceptedControls();
	Win32::Daemon::AcceptedControls(0);
	if (!Win32::Daemon::StartService()) {
		my $error = "Can't start Windows service dispatcher";
		$log->error($error);
		die "$error\n";
	}

	# StartService returns before the native dispatcher has registered with SCM.
	my $deadline = time() + 10;
	while (!Win32::Daemon::State() && time() < $deadline) {
		sleep(0.05);
	}

	if (Win32::Daemon::State() != SERVICE_START_PENDING) {
		Win32::Daemon::StopService();
		my $error = "Windows service dispatcher did not enter start-pending";
		$log->error($error);
		die "$error\n";
	}

	$initializingService = 1;
	# State supports a wait hint, but Win32::Daemon has no checkpoint API.
	Win32::Daemon::State(SERVICE_START_PENDING, 180_000);
	my $initialized = eval { $init->(); 1 };
	if (!$initialized) {
		my $error = $@;
		$log->error("Windows service initialization failed: $error");
		eval { main::cleanup() };
		warn "Windows service cleanup failed: $@" if $@;
		Win32::Daemon::State({ state => SERVICE_STOPPED, error => 1 });
		Win32::Daemon::StopService();
		$initializingService = 0;
		die $error;
	}

	$initializingService = 0;
	Win32::Daemon::AcceptedControls($controls);

	my $state;
	while ( SERVICE_STOPPED != ($state = Win32::Daemon::State()) ) {
		if ( SERVICE_START_PENDING == $state ) {
			main::INFOLOG && $log->is_info && $log->info("Running Windows Service...");
			$class->{osDetails}->{runningAsService} = 1;
			Win32::Daemon::State( SERVICE_RUNNING );
		}
		elsif ( SERVICE_PAUSE_PENDING == $state ) {
			main::INFOLOG && $log->is_info && $log->info("Pausing Windows Service...");
			Win32::Daemon::State( SERVICE_PAUSED );
		}
		elsif ( SERVICE_CONTINUE_PENDING == $state ) {
			main::INFOLOG && $log->is_info && $log->info("Resuming Windows Service...");
			Win32::Daemon::State( SERVICE_RUNNING );
		}
		elsif ( SERVICE_STOP_PENDING == $state ) {
			main::INFOLOG && $log->is_info && $log->info("Stopping Windows Service...");
			Win32::Daemon::State( SERVICE_STOPPED );
		}
		elsif ( SERVICE_RUNNING == $state ) {
			last if main::idle();
		}
	}

	Win32::Daemon::StopService();
} }

sub initAborted {
	my ($class, $status) = @_;
	return unless $initializingService;
	$initializingService = 0;

	# Diagnostics must not prevent failure reporting or change the exit status.
	eval { $log->error("Windows service initialization exited before completion (status $status)") };
	my $logError = $@;
	eval { main::cleanup() };
	my $cleanupError = $@;
	Win32::Daemon::State({ state => SERVICE_STOPPED, error => 1 });
	Win32::Daemon::StopService();
	eval { warn "Windows service diagnostic failed: $logError" } if $logError;
	eval { warn "Windows service cleanup failed: $cleanupError" } if $cleanupError;
	$? = $status;
}

sub getUpdateParams {
	my ($class, $url) = @_;

	return if main::SCANNER;

	return {
		cb => sub {
			my ($file) = @_;

			if ($file) {
				my ($version, $revision) = $file =~ /(\d+\.\d+\.\d+)(?:.*?(\d{5,}))?/;
				$::newVersion = Slim::Utils::Strings::string('SERVER_WINDOWS_UPDATE_AVAILABLE', $version, ($revision || 0), Slim::Utils::Network::hostName(), $file);
			}
		}
	};
}

sub canAutoUpdate      { $_[0]->runningFromSource ? 0 : 1 }
sub installerExtension { 'exe' }
sub installerOS        { 'win64' }

# only allow restarting if we are running as a service
sub canRestartServer   {
	my ($class) = @_;

	return 1 if $class->{osDetails}->{runningAsService};

	$log ||= Slim::Utils::Log::logger('server');
	$log->error("Can't restart server lack of full script path");
	return 0;
}

sub restartServer {
	my ($class) = @_;

	# force exit code to make Windows Service Manager restart the service
	exit RESTART_STATUS if $class->{osDetails}->{runningAsService};
}

1;