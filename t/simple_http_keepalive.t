#!/usr/bin/perl

# Run from the server directory with the CPAN/arch paths in t/README.md.
# Use the bundled HTTP clients, but the system Test::More.
use strict;
use warnings;
use Test::More;
use lib '.', 'CPAN';
use EV;
use File::Temp qw(tempdir);
use HTTP::Daemon;
use IO::Select;
use Time::HiRes ();

use constant {
	DEBUGLOG => 0, INFOLOG => 0, PERFMON => 0, ISWINDOWS => 0, SCANNER => 1,
};

# Stub the server environment. Async::HTTP uses the real event
# loop, sockets and timers, and SimpleSyncHTTP uses LWP as in the scanner.
my $tmp = tempdir(CLEANUP => 1);
BEGIN {
	$INC{'Slim/Utils/Cache.pm'} = 1;
	$INC{'Slim/Networking/Async/DNS.pm'} = 1;

	$INC{'Slim/Utils/Log.pm'} = 1;
	package Slim::Utils::Log;
	sub import {
		no strict 'refs';
		*{caller() . '::logger'} = sub { bless {}, __PACKAGE__ };
		*{caller() . '::logError'} = sub { die @_ };
	}
	sub warn {}

	$INC{'Slim/Utils/Prefs.pm'} = 1;
	package Slim::Utils::Prefs;
	sub import { no strict 'refs'; *{caller() . '::preferences'} = sub { bless {}, __PACKAGE__ } }
	sub get {
		return $tmp if $_[1] eq 'cachedir';
		return 5 if $_[1] eq 'remotestreamtimeout';
		return;
	}

	$INC{'Slim/Utils/Misc.pm'} = 1;
	package Slim::Utils::Misc;
	sub userAgentString { 'LMS test' }

	package Slim::Utils::Network;
	sub ip_is_ipv4 { $_[0] eq '127.0.0.1' }
	sub blocking { $_[0]->blocking($_[1]) }
}

use Slim::Networking::SimpleAsyncHTTP;
use Slim::Networking::SimpleSyncHTTP;

my @servers = map { HTTP::Daemon->new(LocalAddr => '127.0.0.1', Listen => 10) or die "listen: $!" } 1 .. 2;
our ($url, $otherUrl) = map { $_->url } @servers;
my $pid = fork();
die "fork: $!" unless defined $pid;
if (!$pid) {
	alarm 30;
	serve(@servers);
	exit;
}
END {
	if ($pid) {
		local $?;
		kill 'TERM', $pid;
		waitpid $pid, 0;
	}
}
$_->close for @servers;
alarm 30;

Slim::Networking::Async::HTTP::init();

for my $name (qw(async sync)) {
	subtest "$name connection reuse" => sub {
		my $request = $name eq 'async' ? \&asyncRequest : \&syncRequest;
		my $first = $request->(get => 'first', keepAlive => 1);
		my $second = $request->(get => 'second', keepAlive => 1);
		my $id = connection($first);
		is(connection($second), $id, 'another client reuses the connection');
		is($first->content, '/first', 'the original response is intact');
		is($second->content, '/second', 'the next request gets its own body');

		isnt(connection($request->(get => 'default')), $id, 'reuse is opt-in');
		isnt(connection($request->(post => 'post', keepAlive => 1)), $id, 'POST does not use an idle connection');
		my $last = connection($request->(get => 'close', keepAlive => 1));
		my $next = connection($request->(get => 'next', keepAlive => 1));
		isnt($next, $last, 'honour Connection: close');

		local $url = $otherUrl;
		isnt(connection($request->(get => 'other', keepAlive => 1)), $next, 'do not reuse across ports');
	};
}

subtest 'sync redirects between schemes' => sub {
	# Observe the cache after LWP prepares each hop, without needing TLS.
	my %cache;
	no warnings 'redefine';
	local *LWP::UserAgent::send_request = sub {
		my ($ua, $request) = @_;
		my $scheme = $request->uri->scheme;
		$cache{$scheme} = $ua->conn_cache;
		return HTTP::Response->new(200) if $scheme eq 'https';
		my $target = $request->uri->clone;
		$target->scheme('https');
		my $response = HTTP::Response->new(302, 'Found', [ Location => "$target" ]);
		$response->request($request);
		return $response;
	};

	syncRequest(get => 'redirect', keepAlive => 1);
	ok($cache{http} && $cache{https}, 'both hops use a connection cache');
	isnt($cache{http}, $cache{https}, 'HTTPS cannot pick up a plain socket on the same host and port');
};

subtest 'custom sockets and downloads stay out of the async pool' => sub {
	my $first = connection(asyncRequest(get => 'first', keepAlive => 1));
	my %options = (options => {}, socks => {}, insecureHTTPS => 1, saveAs => "$tmp/download");
	for my $option (sort keys %options) {
		my $http = asyncRequest(get => 'custom', keepAlive => 1, $option => $options{$option});
		isnt(connection($http), $first, "$option opens a new connection");
		my $next = asyncRequest(get => 'next', keepAlive => 1);
		is(connection($next), $first, "$option leaves the pooled connection alone");
	}
};

subtest 'retry only a stale connection' => sub {
	my $first = connection(asyncRequest(get => 'first', keepAlive => 1));
	my $retry = connection(asyncRequest(get => 'drop', keepAlive => 1));
	isnt($retry, $first, 'reconnect after EOF before the response');
	is(connection(asyncRequest(get => 'next', keepAlive => 1)), $retry, 'the new connection can be reused');

	# /error would succeed on a retry. /twice closes the first two attempts.
	my $error = asyncRequest(get => 'error', keepAlive => 1);
	is($error->error, '503 Service Unavailable', 'do not retry an HTTP error');

	connection(asyncRequest(get => 'first', keepAlive => 1));
	my $failed = asyncRequest(get => 'twice', keepAlive => 1);
	like($failed->error, qr/Error reading headers/, 'give up if the fresh connection also fails');
};

subtest 'at most six idle connections per server' => sub {
	my %first = map { $_ => 1 } parallelGets(7);
	is(scalar keys %first, 7, 'in-flight requests have their own connections');
	my @reused = grep { $first{$_} } parallelGets(7);
	is(scalar @reused, 6, 'the next batch can reuse six');
};

alarm 0;
done_testing();

sub connection {
	my ($http) = @_;
	die $http->url . ': ' . $http->error if $http->error;
	return $http->headers->header('X-Connection') || die 'Missing connection ID';
}

sub asyncRequest {
	my ($method, $path, %params) = @_;
	my $done;
	my $cb = sub { $done = 1 };
	my $http = Slim::Networking::SimpleAsyncHTTP->new($cb, $cb, \%params);
	$http->$method("$url$path");
	EV::run(EV::RUN_ONCE) until $done;
	return $http;
}

sub syncRequest {
	my ($method, $path, %params) = @_;
	my $http = Slim::Networking::SimpleSyncHTTP->new(\%params);
	return $http->$method("$url$path");
}

sub parallelGets {
	my ($count) = @_;
	my @responses;
	my $cb = sub { push @responses, shift };
	for (1 .. $count) {
		Slim::Networking::SimpleAsyncHTTP->new($cb, $cb, { keepAlive => 1 })->get("${url}parallel");
	}
	EV::run(EV::RUN_ONCE) until @responses == $count;
	return map { connection($_) } @responses;
}

# Number accepted connections, not requests. A stale connection only
# closes *after* reading the request, so there is no race with the client
# checking for EOF before reuse.
sub serve {
	my $select = IO::Select->new(@_);
	my ($serial, %id, %attempts);
	while (1) {
		for my $socket ($select->can_read) {
			if ($socket->isa('HTTP::Daemon')) {
				my $client = $socket->accept or die "accept: $!";
				$id{$client} = ++$serial;
				$select->add($client);
				next;
			}
			my $request = $socket->get_request;
			if ($request) {
				my $path = $request->uri->path;
				next if respond($socket, $id{$socket}, $request, ++$attempts{$path});
			}
			$select->remove($socket);
			$socket->close;
		}
	}
}

sub respond {
	my ($socket, $id, $request, $attempt) = @_;
	my $path = $request->uri->path;
	return if $path eq '/drop' && $attempt == 1;
	return if $path eq '/twice' && $attempt <= 2;

	my $status = $path eq '/error' && $attempt == 1 ? 503 : 200;
	my $response = HTTP::Response->new($status);
	$response->header('X-Connection' => $id);
	$response->content($path);

	# For /close leave the socket open: the client must act on the header,
	# not discover EOF on its next request.
	my $close = ($request->header('Connection') || '') eq 'close';
	$response->header(Connection => 'close') if $close || $path eq '/close';
	$socket->send_response($response);
	return !$close;
}
