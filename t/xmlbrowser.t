#!/usr/bin/perl

# Run from the server directory: perl t/xmlbrowser.t
use strict;
use warnings;
use FindBin qw($Bin);
use Test::More;
use JSON::PP qw(encode_json decode_json);
use lib "$Bin/..", "$Bin/../lib";
BEGIN { push @INC, "$Bin/../CPAN" }

my %prefs = (playtrackalbum => 1, titleFormat => [''], titleFormatWeb => 0);
sub Prefs::get { $prefs{$_[1]} }

# Use the real dispatcher and XMLBrowser, without a running server.
BEGIN {
	no strict 'refs';
	*{"main::$_"} = sub () { 0 } for qw(DEBUGLOG INFOLOG ISWINDOWS ISMAC PERFMON SCANNER STATISTICS WEBUI);
	$INC{"Slim/$_.pm"} = 1 for qw(Formats/XML Music/TitleFormatter Music/VirtualLibraries
		Utils/Alarm Utils/Cache Utils/Log Utils/Misc Utils/OSDetect Utils/Prefs
		Utils/Scanner/Local Utils/Strings Utils/Text Utils/Unicode Web/ImageProxy);
	$INC{'JSON/XS.pm'} = 1; # only used by unrelated commands
	sub JSON::XS::import { }
	sub Slim::Utils::Misc::import { }
	sub Slim::Utils::Log::import { *{caller() . '::logger'} = sub {} }
	sub Slim::Utils::Prefs::import { *{caller() . '::preferences'} = sub { 'Prefs' } }
	sub Slim::Utils::Strings::string { $_[0] }
	sub Slim::Utils::Strings::import { *{caller() . '::cstring'} = sub { $_[1] } }
	sub Slim::Control::Request::logError { die @_ }
	sub Slim::Utils::PluginManager::isEnabled { 0 }
	sub Slim::Control::XMLBrowser::proxiedImage { $_[0] }
	sub Slim::Web::ImageProxy::import { }
	sub Slim::Utils::Misc::createUUID { '12345678' }
	sub Slim::Utils::Cache::new { 'Cache' }
	sub Cache::set { }
}
use Slim::Control::XMLBrowser;

Slim::Control::Request::init();
my $player = $Slim::Player::Client::clientHash{test} = bless {}, 'Player';
my @commands;
sub Slim::Player::Client::getClient { $_[0] && $Slim::Player::Client::clientHash{$_[0]} }
sub Player::id { 'test' }
sub Player::revision { '8.0' }
sub Player::execute { push @commands, $_[1] }
sub Prefs::client { $_[0] }
sub Slim::Music::Info::setRemoteMetadata {}
sub main::idleStreams {}

my $legacy = { type => 'audio', name => 'Legacy', playall => 1, url => 'test://3' };
my $linked = { %$legacy, menuLink => 'test:track:3' };
my $page = { link => 'test:album:1' };
my $menu = menu({ query => $page, items => [$legacy] });
is($menu->{base}{actions}{play}{params}{link}, 'test:album:1', 'legacy pages keep the common link');
ok(!exists $menu->{item_loop}[0]{params}{link}, 'legacy rows do not override the page');

$prefs{playtrackalbum} = 0;
$menu = menu({ query => $page, items => [$legacy, $linked, { name => 'Artist', menuLink => 'test:artist:2' }] });
my ($positional, $song, $artist) = @{$menu->{item_loop}};
is_deeply($menu->{base}{actions}{play}{cmd}, ['test', 'playlist', 'play'], 'linked songs use the common play command');
ok(!exists $menu->{base}{actions}{play}{params}{link}, 'the page cannot override a row link');
is($positional->{params}{link}, 'test:album:1', 'positional sibling still addresses the page');
is($positional->{params}{touchToPlay}, '12345678.0', 'row zero keeps its position');
is_deeply($song->{params}, { item_id => 'row1', xmlbrowserRow => 1, link => 'test:track:3', isContextMenu => 1 }, 'linked playback is not positional');
is_deeply($artist->{actions}{go}{cmd}, ['test', 'items'], 'open a linked artist');
menu(sub {
	my ($client, $callback, $args) = @_;
	is($args->{params}{link}, 'test:artist:2', 'the plugin receives the destination');
	ok(!exists $args->{params}{item_id}, 'the synthetic row id is only for the client');
	ok(!exists $args->{params}{xmlbrowserRow}, 'the marker stays in XMLBrowser');
}, %{$artist->{actions}{go}{params}});
menu(sub {
	is($_[2]{params}{item_id}, 'row1', 'a legacy plugin can use both a link and its own row id');
}, item_id => 'row1', link => 'test:artist:2');

$menu = menu({ items => [
	{ name => 'Artist', menuLink => 'other:artist:2' },
	{ %$legacy, menuLink => 'other:track:3' },
] });
my ($browse, $play) = map { $_->{actions} } @{$menu->{item_loop}};
is_deeply($browse->{go}{cmd}, ['other', 'items'], 'open a row with the plugin named by its link');
is($browse->{go}{params}{link}, 'other:artist:2', 'pass the artist link unchanged');
for my $action (qw(play add add-hold)) {
	my $method = $action eq 'add-hold' ? 'insert' : $action;
	is_deeply($play->{$action}{cmd}, ['other', 'playlist', $method], "$action uses the other plugin");
	is_deeply($play->{$action}{params}, { menu => 1, link => 'other:track:3', item_id => 'row1', xmlbrowserRow => 1 }, "$action targets the linked song");
}

$menu = menu({ items => [{
	name => 'Episode', enclosure => { type => 'audio/mpeg', url => 'test://1' }, menuLink => 'other:track:7',
}] });
is_deeply($menu->{item_loop}[0]{actions}{play}{cmd}, ['other', 'playlist', 'play'],
	'an audio enclosure plays through its own service');

$prefs{playtrackalbum} = 1;

subtest 'default More on a linked song' => sub {
	my $page = menu({ items => [$legacy, $linked] });
	my $more = $page->{item_loop}[1]{actions}{more};
	my $result = menu({ items => [$linked] }, %{$more->{params}}, xmlBrowseInterimCM => 1);
	is_deeply([map { $_->{text} } @{$result->{item_loop}}],
		[qw(ADD_TO_END PLAY_NEXT PLAY JIVE_SAVE_TO_FAVORITES), 'TITLE: Legacy', 'URL: test://3'],
		'keep the song controls and details when the link resolves to a one-song feed');
	is($result->{item_loop}[2]{actions}{go}{params}{link}, 'test:track:3', 'play the linked song');
};

subtest 'search fields on a linked page' => sub {
	my $result = menu({ query => $page, items => [
		{ name => 'Search', type => 'search', isContextMenu => 1 },
		{ name => 'Albums', type => 'search', menuLink => 'test:search:albums' },
		{ name => 'Artists', type => 'search', menuLink => 'other:search:artists', cachesearch => 0 },
	] });
	my ($plain, $local, $other) = map { $_->{actions}{go} } @{$result->{item_loop}};
	ok(!exists $plain->{params}{isContextMenu}, 'positional search sends only search and page parameters');
	is($plain->{params}{link}, 'test:album:1', 'a positional search keeps the parent page');
	is($plain->{params}{item_id}, '12345678.0', 'a positional search keeps its path');
	is($local->{params}{link}, 'test:search:albums', 'search by its own link');
	is($local->{params}{search}, '__TAGGEDINPUT__', 'local search sends the input');
	is_deeply($other->{cmd}, ['other', 'items'], 'search on another service');
	is($other->{params}{link}, 'other:search:artists', 'foreign search gets its own destination');
	is($other->{params}{search}, '__TAGGEDINPUT__', 'foreign search sends the input');
	is($other->{params}{cachesearch}, 0, 'foreign search keeps the cache preference');
};

$menu = menu({ items => [{
	%$legacy, menuLink => 'other:track:3',
	itemActions => { play => { command => ['test', 'prepare'] } },
}] });
my $actions = $menu->{item_loop}[0]{actions};
is_deeply($actions->{play}{cmd}, ['test', 'prepare'], 'an explicit play action takes precedence over the link');
is_deeply($actions->{add}{cmd}, ['other', 'playlist', 'add'], 'the link still supplies missing actions');

$menu = menu({ items => [$legacy, $legacy] }, link => 'test:album:1', xmlbrowserPlayControl => 0);
is_deeply($menu->{item_loop}[2]{actions}{go}{params},
	{ menu => 1, item_id => '12345678.0' }, 'legacy confirmation does not forward the page link');

my $first = { type => 'audio', name => 'One', playall => 1, url => 'test://1' };
subtest 'a link addresses one song, not the playlist' => sub {
	my $feed = { query => $page, items => [$first, $linked, { %$legacy, menuLink => 'other:track:3' }] };
	Slim::Control::Request::addDispatch(['test', 'playlist', '_method'],
		[1, 1, 1, sub { Slim::Control::XMLBrowser::cliQuery('test', $feed, shift) }]);
	my $result = menu($feed);
	for my $index (0 .. 2) {
		@commands = ();
		tap($result, $index);
		is_deeply(\@commands, [['playlist', 'loadtracks', 'listref', [qw(test://1 test://3 test://3)], undef, $index]],
			"row $index uses positional album playback");
	}
	@commands = ();
	is($result->{item_loop}[1]{actions}{add}{params}{link}, 'test:track:3', 'Add still addresses the song');
	is($result->{item_loop}[2]{actions}{'add-hold'}{params}{link}, 'other:track:3', 'Insert uses the foreign link');
};

done_testing();

sub menu {
	my ($feed, %params) = @_;
	Slim::Control::Request::addDispatch(['test', 'items', '_index', '_quantity'],
		[0, 1, 1, sub { Slim::Control::XMLBrowser::cliQuery('test', $feed, shift) }]);
	my $index = delete $params{_index} // 0;
	my $quantity = delete $params{_quantity} // 100;
	my $request = Slim::Control::Request::executeRequest(undef,
		['test', 'items', $index, $quantity, 'menu:1', map { "$_:$params{$_}" } keys %params]);
	return $request->getResults;
}

# Like a Jive client, combine the common action with the tapped row's
# parameters. Send only what survives the JSON round trip back to LMS.
sub tap {
	my ($menu, $index) = @_;
	my $row = $menu->{item_loop}[$index];
	my $action = $row->{actions}{$row->{goAction}} || $menu->{base}{actions}{$row->{goAction}};
	my %params = %{$action->{params}};
	%params = (%params, %{$row->{$action->{itemsParams}}}) if $action->{itemsParams};
	my $cmd = [@{$action->{cmd}}, map { "$_:$params{$_}" } keys %params];
	return Slim::Control::Request::executeRequest($player, decode_json(encode_json($cmd)));
}
