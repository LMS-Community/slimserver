#!/usr/bin/perl

# Test for Slim::Schema::RemotePlaylist::getNextEntry walking a Song's own list
# of entries, when another scan of the same playlist URL has replaced the shared one.
# Run from the server directory: perl t/remote_playlist_next_entry.t

use strict;
use warnings;

use FindBin qw($Bin);
use Test::More;

BEGIN { chdir "$Bin/.." or die "chdir: $!" }
use lib '.';

BEGIN {
	no strict 'refs';

	*{'main::DEBUGLOG'} = sub () { 0 };
	*{'main::INFOLOG'}  = sub () { 0 };

	$INC{'Slim/Utils/Log.pm'} = 1;
	*{'Slim::Utils::Log::import'} = sub { *{caller() . '::logger'} = sub { bless {}, 'Slim::Utils::Log' } };

	$INC{'Slim/Music/Info.pm'} = 1;
	*{'Slim::Music::Info::isSong'}     = sub { $_[1] eq 'mp3' };
	*{'Slim::Music::Info::isPlaylist'} = sub { $_[1] eq 'm3u' };

	$INC{'Slim/Schema/RemoteTrack.pm'} = 1;
	*{'Slim::Schema::RemoteTrack::mk_accessor'} = sub {
		my ($class, $type, @names) = @_;
		for my $name (@names) {
			*{"${class}::$name"} = sub { my $self = shift; $self->{$name} = shift if @_; $self->{$name} };
		}
	};
}

use Slim::Schema::RemotePlaylist;

# what the real Slim::Schema::RemoteTrack has, for the nested playlist
Slim::Schema::RemotePlaylist->mk_accessor('rw', qw(url content_type));

sub track { bless { url => $_[0], content_type => $_[1] || 'mp3' }, 'Track' }
sub Track::url          { $_[0]->{url} }
sub Track::content_type { $_[0]->{content_type} }

my $station = track('http://example.com/station.mp3');
my $adA     = track('http://example.com/ad.mp3?skey=1');
my $adB     = track('http://example.com/ad.mp3?skey=2');

my $playlist = bless {}, 'Slim::Schema::RemotePlaylist';

# player A scanned the playlist, then player B scanned it again and got another ad
my @entriesA = ($adA, $station);
$playlist->setTracks([ $adB, $station ]);

is($playlist->getNextEntry({ after => $adA }), undef, 'shared list: A\'s ad is gone, nothing follows');
is($playlist->getNextEntry({ tracks => \@entriesA, after => $adA }), $station, 'own list: the station follows A\'s ad');
is($playlist->getNextEntry({ tracks => \@entriesA }), $adA, 'own list: starts with A\'s ad');
is($playlist->getNextEntry({ tracks => \@entriesA, after => $station }), undef, 'own list: nothing after the station');
is($playlist->getNextEntry(), $adB, 'no args: first entry of the shared list');

# a nested playlist is still walked as before
my $nested = bless {}, 'Slim::Schema::RemotePlaylist';
$nested->content_type('m3u');
$nested->url('http://example.com/nested.m3u');
$nested->setTracks([ $station ]);
is($playlist->getNextEntry({ tracks => [ $adA, $nested ], after => $adA }), $station, 'own list: into a nested playlist');

done_testing();
