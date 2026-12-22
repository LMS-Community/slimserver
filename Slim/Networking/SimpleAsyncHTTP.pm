package Slim::Networking::SimpleAsyncHTTP;

# Logitech Media Server Copyright 2003-2024 Logitech.
# Lyrion Music Server Copyright 2024-2026 Lyrion Community.
# This program is free software; you can redistribute it and/or
# modify it under the terms of the GNU General Public License,
# version 2.

# this class provides non-blocking http requests from Lyrion Music Server.
# That is, use this class for your http requests to ensure that
# Lyrion Music Server does not become unresponsive, or allow music to pause,
# while your code waits for a response

# This class is intended for plugins and other code needing simply to
# process the result of an http request.  If you have more complex
# needs, i.e. handle an http stream, or just interested in headers,
# take a look at HttpAsync.

# more documentation at end of file.

use strict;

use base qw(Slim::Networking::SimpleHTTP::Base);

use IO::Select;

use Slim::Networking::Async::HTTP;
use Slim::Networking::Select;
use Slim::Utils::Log;
use Slim::Utils::Timers;

# Seconds a connection may sit unused and still be reused. Servers often close it earlier, most after 4 minutes
# or more. A router might drop it without telling us if it's much longer, and then a request has to time out first.
use constant MAX_IDLE => 300;

# Unused connections to keep per server, as many as browsers open
use constant MAX_IDLE_CONNECTIONS => 6;

my $log = logger('network.asynchttp');

my %idle;   # scheme://host:port => list of Async::HTTP objects with an open connection

sub init {}

sub new {
	my $class = shift;

	my $self = $class->SUPER::new();

	$self->cb(shift);
	$self->ecb(shift);
	$self->_params( shift || {} );
	$self->_log($log);

	return $self;
}

sub hasSSL {
	Slim::Networking::Async::HTTP->hasSSL()
}

# Parameters are passed to Net::HTTP::NB::formatRequest, meaning you
# can override default headers, and pass in content.
# Examples:
# $http->post("www.somewhere.net", 'content goes here');
# $http->post("www.somewhere.net", 'Content-Type' => 'application/x-foo', 'Other-Header' => 'Other Value', 'conent goes here');
sub _createHTTPRequest {
	my $self = shift;

	my ($request, $timeout) = $self->SUPER::_createHTTPRequest(@_);

	# in case of a cached response we'd return without any response data
	return unless $request && $timeout;

	my $params = $self->_params || {};

	# The pool is shared by all plugins. Don't share custom sockets or an open download file.
	my $keepAlive = $params->{keepAlive} && !$params->{saveAs}
		&& !$params->{options} && !$params->{socks} && !$params->{insecureHTTPS};

	$request->protocol('HTTP/1.1') if $keepAlive;

	my $args = {
		request     => $request,
		maxRedirect => $params->{maxRedirect},
		saveAs      => $params->{saveAs},
		Timeout     => $timeout,
		onError     => \&onError,
		onBody      => \&onBody,
		passthrough => [ $self, $keepAlive ],
	};

	my $http = $keepAlive && $request->method eq 'GET' && _idleConnection($request->uri);
	return Slim::Networking::Async::HTTP->new( $params )->send_request($args) unless $http;

	# If the server just closed the connection, try once more on a new one.
	# Keep the original arguments for the retry, without a reference back to this callback.
	my $retry = sub {
		my ($http, $error) = @_;
		return onError(@_) if $http->response;

		main::INFOLOG && $log->is_info && $log->info("Reused connection failed ($error), reconnecting");
		Slim::Networking::Async::HTTP->new( $params )->send_request($args);
	};

	# Async::write_async takes the timeout for the first response byte from the socket.
	$http->socket->timeout($timeout);
	$http->send_request( { %$args, onError => $retry } );
}

# An open connection can be reused if it has nothing to read: a closed one is
# readable (EOF), and left over data would be taken for the next response.
sub _idleConnection {
	my $uri = shift;

	my $connections = $idle{_server($uri)} || return;

	while (my $http = pop @$connections) {
		Slim::Utils::Timers::killTimers($http, \&_closeIdle);

		my $socket = $http->socket || next;
		Slim::Networking::Select::removeRead($socket);

		return $http unless $socket->_rbuf_length || ($socket->can('pending') && $socket->pending)
			|| IO::Select->new($socket)->can_read(0);

		$http->disconnect;
	}

	return;
}

sub _keepConnection {
	my $http = shift;

	# it has been closed if the server didn't want to keep it
	my $socket = $http->socket || return;
	$socket->set( passthrough => undef );

	# The server preference can also disable certificate verification.
	return $http->disconnect if $http->insecureHTTPS;

	my $connections = $idle{_server($http->request->uri)} ||= [];
	return $http->disconnect if @$connections >= MAX_IDLE_CONNECTIONS;

	push @$connections, $http;
	Slim::Utils::Timers::setTimer($http, Time::HiRes::time() + MAX_IDLE, \&_closeIdle);

	# nothing is expected any more, so this is the server closing it
	Slim::Networking::Select::addRead($socket, sub { _closeIdle($http) });
}

sub _closeIdle {
	my $http = shift;

	Slim::Utils::Timers::killTimers($http, \&_closeIdle);

	my $server = _server($http->request->uri);
	$idle{$server} = [ grep { $_ != $http } @{ $idle{$server} || [] } ];
	$http->disconnect;
}

sub _server {
	my $uri = shift;
	return lc($uri->scheme . '://' . $uri->host . ':' . $uri->port);
}

sub onError {
	my ( $http, $error, $self ) = @_;

	my $uri = $http->request->uri;

	# If we have a cached copy of this request, we can use it
	if ( $self->cachedResponse ) {

		$log->warn("Failed to connect to $uri, using cached copy. ($error)");

		return $self->sendCachedResponse();
	}
	else {
		$log->warn("Failed to connect to $uri ($error)");
	}

	$self->error( $error );

	main::PERFMON && (my $now = AnyEvent->time);

	$self->ecb->( $self, $error, $http->response );

	main::PERFMON && $now && Slim::Utils::PerfMon->check('async', AnyEvent->time - $now, undef, $self->ecb);

	return;
}

sub onBody {
	my ( $http, $self, $keepAlive ) = @_;

	my $req = $http->request;
	my $res = $http->response;

	_keepConnection($http) if $keepAlive;

	if ( main::DEBUGLOG && $log->is_debug ) {
		$log->debug(sprintf("status for %s is %s", $self->url, $res->status_line ));
	}

	$self->code( $res->code );
	$self->mess( $res->message );
	$self->headers( $res->headers );

	if ( !$http->saveAs ) {

		my $params = $self->_params;
		my $client = $params->{params}->{client};

		# Check if we are cached and got a "Not Modified" response
		if ( my $response = $self->isNotModifiedResponse($res) ) {
			return $self->sendCachedResponse();
		}

		$self->processResponse($res);
	}

	main::DEBUGLOG && $log->debug("Done");

	main::PERFMON && (my $now = AnyEvent->time);

	$self->cb->( $self );

	main::PERFMON && $now && Slim::Utils::PerfMon->check('async', AnyEvent->time - $now, undef, $self->cb);

	return;
}

sub sendCachedResponse {
	my $self = shift;

	$self->prepareCachedResponse();

	main::PERFMON && (my $now = AnyEvent->time);

	$self->cb->( $self );

	main::PERFMON && $now && Slim::Utils::PerfMon->check('async', AnyEvent->time - $now, undef, $self->cb);

	return;
}

# some helpers to keep backwards compatibility
*_cacheKey = \&Slim::Networking::SimpleHTTP::Base::_cacheKey;
*hasZlib = \&Slim::Networking::SimpleHTTP::Base::hasZlib;

sub close { }

1;

__END__

=head1 NAME

Slim::Networking::SimpleAsyncHTTP - asynchronous non-blocking HTTP client

=head1 SYNOPSIS

use Slim::Networking::SimpleAsyncHTTP

sub exampleErrorCallback {
    my $http = shift;

    print("Oh no! An error!\n");
}

sub exampleCallback {
    my $http = shift;

    my $content = $http->content();

    my $data = $http->params('mydata');

    print("Got the content and my data.\n");
}


my $http = Slim::Networking::SimpleAsyncHTTP->new(
	\&exampleCallback,
	\&exampleErrorCallback,
	{
		mydata'  => 'foo',
		cache    => 1,       # optional, cache result of HTTP request
		expires  => 3600,    # optional, specify the length of time to cache (in seconds)
		options  => { key/value },  # optional set of key/value pairs for the underlying socket
		socks    => { key/value },  # optional use of socks tunnel
		insecureHTTPS => 1,  # optional, allow HTTPS connections with invalid certificates
		keepAlive => 1,      # optional, keep the connection open for the next GET to the same server.
		                     # Ignored with saveAs, options, socks or insecureHTTPS.
	}
);

# sometime after this call, our exampleCallback will be called with the result
$http->get("https://www.lyrion.org");

# that's all folks.

=head1 DESCRIPTION

This class provides a way within the Lyrion Music Server to make an http
request in an asynchronous, non-blocking way.  This is important
because the server will remain responsive and continue streaming audio
while your code waits for the response.

=cut
