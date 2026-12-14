package Slim::Web::Extensions;

# Lyrion Music Server Copyright 2026 Lyrion Community.
# This program is free software; you can redistribute it and/or
# modify it under the terms of the GNU General Public License,
# version 2.

# Proxy for applet downloads: SqueezePlay based players can't do https. Instead of the
# original URL they are given /extension/<sha1>. We look up the applet with that digest
# in the extension repositories, download it, verify its digest and serve it from a
# local cache.

use strict;

use Digest::SHA1;
use File::Path qw(mkpath);
use File::Spec::Functions qw(catdir catfile);
use HTTP::Status qw(RC_OK RC_NOT_FOUND RC_BAD_GATEWAY RC_METHOD_NOT_ALLOWED RC_INTERNAL_SERVER_ERROR);

use Slim::Networking::Select;
use Slim::Networking::SimpleAsyncHTTP;
use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Timers;
use Slim::Web::Pages;

use constant CACHE_TTL      => 7 * 86400;
use constant PURGE_INTERVAL => 86400;

my $log = logger('server.plugins');
my $prefs = preferences('server');

# sha => [ callbacks waiting for the download ]
my %pending;

sub init {
	Slim::Web::Pages->addRawFunction(qr{^/extension/[0-9a-fA-F]{40}$}, \&handler);

	Slim::Utils::Timers::setTimer(undef, Time::HiRes::time() + 60, \&_purgeCache);
}

sub handler {
	my ($httpClient, $response) = @_;

	my $request = $response->request;

	warn $request->uri->path;
	my ($sha) = $request->uri->path =~ m{^/extension/([0-9a-fA-F]{40})$};
	$sha = lc($sha);

	if ($request->method ne 'GET' && $request->method ne 'HEAD') {
		return _sendError($httpClient, $response, RC_METHOD_NOT_ALLOWED);
	}

	my $file = _cacheFile($sha) || return _sendError($httpClient, $response, RC_INTERNAL_SERVER_ERROR);

	# don't process further requests on this connection, and don't time out while we're busy
	Slim::Networking::Select::removeRead($httpClient);
	Slim::Utils::Timers::killTimers($httpClient, \&Slim::Web::HTTP::closeHTTPSocket);

	require Slim::Utils::ExtensionsManager;

	# always validate against the repositories, even if we have a cached copy, to only serve what's currently listed
	Slim::Utils::ExtensionsManager->findExtensionBySha('applet', $sha, sub {
		my $entry = shift;

		if (!$entry || $entry->{url} !~ /^https?:/i) {
			main::INFOLOG && $log->is_info && $log->info("No https applet found for digest $sha");
			return _sendError($httpClient, $response, RC_NOT_FOUND);
		}

		if (-f $file) {
			main::INFOLOG && $log->is_info && $log->info("Serving $entry->{name} from cache: $file");
			return _sendFile($httpClient, $response, $file);
		}

		_download($entry, $sha, $file, sub {
			if (shift) {
				_sendFile($httpClient, $response, $file);
			}
			else {
				_sendError($httpClient, $response, RC_BAD_GATEWAY);
			}
		});
	});

	return;
}

sub _download {
	my ($entry, $sha, $file, $cb) = @_;

	# only download once if several players ask for the same file at the same time
	if ($pending{$sha}) {
		push @{$pending{$sha}}, $cb;
		return;
	}

	$pending{$sha} = [ $cb ];

	my $tmpFile = "$file.part";
	unlink $tmpFile;

	my $done = sub {
		my $ok = shift;
		unlink $tmpFile;
		$_->($ok) for @{ delete $pending{$sha} || [] };
	};

	main::INFOLOG && $log->is_info && $log->info("Downloading $entry->{name} from $entry->{url}");

	Slim::Networking::SimpleAsyncHTTP->new(
		sub {
			my $digest = -f $tmpFile ? _getDigest($tmpFile) : '';

			if ($digest ne $sha) {
				$log->error("Digest mismatch for $entry->{name} from $entry->{url}: expected $sha, got " . ($digest || 'nothing'));
				return $done->(0);
			}

			if (!rename($tmpFile, $file)) {
				$log->error("Failed to move $tmpFile to $file: $!");
				return $done->(0);
			}

			$done->(1);
		},
		sub {
			my ($http, $error) = @_;
			$log->error("Failed to download $entry->{name} from $entry->{url}: $error");
			$done->(0);
		},
		{
			options => { MaxLineLength => 16 * 1024 },
			saveAs  => $tmpFile,
		}
	)->get($entry->{url}, 'User-Agent' => Slim::Utils::Misc::userAgentString('legacy'));
}

sub _sendFile {
	my ($httpClient, $response, $file) = @_;

	return unless $httpClient->connected;

	# keep files in the cache while they are being used
	utime(undef, undef, $file);

	$response->code(RC_OK);

	if ($response->request->method eq 'HEAD') {
		$response->content_type('application/zip');
		$response->content_length(-s $file);
		$response->header('Connection' => 'close');
		Slim::Web::HTTP::addHTTPResponse($httpClient, $response, \'');
		return;
	}

	Slim::Web::HTTP::sendStreamingFile($httpClient, $response, 'application/zip', $file);
}

sub _sendError {
	my ($httpClient, $response, $code) = @_;

	return unless $httpClient->connected;

	my $body = HTTP::Status::status_message($code);

	$response->code($code);
	$response->content_type('text/plain');
	$response->content_length(length $body);
	$response->header('Connection' => 'close');

	Slim::Web::HTTP::addHTTPResponse($httpClient, $response, \$body);
}

sub _cacheDir {
	my $dir = catdir($prefs->get('cachedir'), 'ExtensionsProxy');
	mkpath($dir) unless -d $dir;
	return -d $dir ? $dir : undef;
}

sub _cacheFile {
	my $sha = shift;
	my $dir = _cacheDir() || return;
	return catfile($dir, "$sha.zip");
}

sub _getDigest {
	my $file = shift;

	open my $fh, '<', $file or return '';
	binmode $fh;

	my $digest = Digest::SHA1->new->addfile($fh)->hexdigest;
	close $fh;

	return $digest;
}

sub _purgeCache {
	Slim::Utils::Timers::killTimers(undef, \&_purgeCache);

	if ( my $dir = _cacheDir() ) {
		my $expiry = time() - CACHE_TTL;

		if (opendir my $dh, $dir) {
			for my $name (readdir $dh) {
				next unless $name =~ /^[0-9a-f]{40}\.zip(?:\.part)?$/;

				my $file = catfile($dir, $name);
				my $mtime = (stat $file)[9];

				if ($mtime && $mtime < $expiry) {
					main::INFOLOG && $log->is_info && $log->info("Removing expired $file");
					unlink $file;
				}
			}

			closedir $dh;
		}
	}

	Slim::Utils::Timers::setTimer(undef, Time::HiRes::time() + PURGE_INTERVAL, \&_purgeCache);
}

1;
