#!/usr/bin/perl

# Run from the server directory: perl t/xmlbrowser.t
use strict;
use warnings;
use FindBin qw($Bin);
use Test::More;
use Digest::MD5 ();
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
	sub Slim::Utils::Misc::safe_md5_hex { Digest::MD5::md5_hex($_[0]) }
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

my $first = { type => 'audio', name => 'One', playall => 1, playAsShown => 1, url => 'test://1' };
my $second = { %$first, name => 'Two', play => 'test://2', url => sub {} };
my $items = [
	{ type => 'playlist', playall => 1, name => 'Disc 1', url => sub {} },
	$first, { type => 'audio', name => 'Unavailable' },
	$second, { %$first, ignore => 1 }, $first,
];
$menu = menu({ items => $items });
is_deeply($menu->{base}{actions}{playShown}{cmd}, ['playlist', 'playshown', [qw(test://1 test://2 test://1)]],
	'only visible playable tracks, in order, even without menuLink');
is_deeply([map { $_->{shown} } @{$menu->{item_loop}}], [undef, { start => 0 }, undef, { start => 1 }, { start => 2 }],
	'zero-based positions count occurrences, not headings or unavailable songs');
is(encode_json($menu->{item_loop}[1]{shown}), '{"start":0}', 'start is a JSON number');
is($menu->{item_loop}[1]{goAction}, 'playShown', 'tap plays from this song');
is($menu->{item_loop}[1]{playAction}, 'playShown', 'play button uses the same list');

$menu = menu({ items => $items }, _index => 5, defeatDestructiveTouchToPlay => 1);
is($menu->{item_loop}[0]{goAction}, 'askShown', 'ask before playing on a later client chunk');
is($menu->{item_loop}[0]{playAction}, 'playShown', 'the Play button still plays the list when a tap would ask');
is($menu->{item_loop}[0]{shown}{start}, 2, 'position still refers to the whole feed');
is_deeply($menu->{base}{actions}{askShown}{cmd}, ['playlist', 'askshown'], 'ask using the playlist query');
is($menu->{base}{actions}{askShown}{params}{songs}, 'test://1 test://2 test://1', 'Jive gets the same URLs as a string');

subtest 'SqueezePlay keeps earlier rows but uses the latest common action' => sub {
	my @tracks = map { +{ %$first, url => "test://$_" } } 1 .. 201;
	my $page = menu({ items => \@tracks }, _quantity => 200);
	my $last = menu({ items => \@tracks }, _index => 200);
	is($last->{playlist_timestamp}, $page->{playlist_timestamp}, 'same list across chunks');

	my $asking = menu({ items => \@tracks }, _quantity => 200, defeatDestructiveTouchToPlay => 1);
	isnt($last->{playlist_timestamp}, $asking->{playlist_timestamp},
		'discard rows that ask before playing when the next chunk no longer offers that action');

	@tracks[0, 1] = @tracks[1, 0];
	my $changed = menu({ items => \@tracks }, _index => 200);
	ok($changed->{playlist_timestamp} && $changed->{playlist_timestamp} ne $page->{playlist_timestamp},
		'discard earlier rows when the order changes without changing the count');
};

$prefs{playtrackalbum} = 0;
$menu = menu({ items => [{ %$linked, playAsShown => 1 }, $first] });
@commands = ();
tap($menu, 1);
is_deeply(\@commands, [['playlist', 'loadtracks', 'listref', ['test://1'], undef, 0]],
	'single-song preference queues only the displayed URL without a menu link');
@commands = ();
is($menu->{item_loop}[1]{shown}{start}, 1, 'Material can still play the list');
is($menu->{item_loop}[0]{shown}{start}, 0, 'linked songs can also opt in');
$prefs{playtrackalbum} = 1;

for my $case (
	['legacy', { items => [$legacy] }],
	['menuLink alone', { items => [$first, $linked] }],
	['callback', { items => [$first, { %$first, url => sub {} }] }],
	['song without URL', { items => [$first, { %$first, url => undef }] }],
	['wrap without name', { items => [$first, { %$legacy, name => undef, title => 'Legacy', wrap => 1 }] }],
	['popup without text', { items => [$first, { %$legacy, name => undef, showBriefly => 1 }] }],
	['legacy enclosure', { items => [$first, { playall => 1, enclosure => { type => 'audio/mpeg', url => 'test://4' } }] }],
	['space in URL', { items => [$first, { %$first, url => 'test://a b' }] }],
	['extra row', { items => [$first, $second], total => 1 }],
	['partial first page', { items => [$first], total => 2 }],
	['partial later page', { items => [$first], offset => 1, total => 2 }],
) {
	my ($why, $feed) = @$case;
	my $result = menu($feed, _index => $feed->{offset} || 0, defeatDestructiveTouchToPlay => 1);
	my $actions = $result->{base}{actions};
	ok(!$actions->{playShown} && !$actions->{askShown} && !(grep { $_->{shown} } @{$result->{item_loop}}), "$why: no partial list");
	is($result->{item_loop}[0]{goAction}, 'playControl', "$why: still asks before playing");
}

$menu = menu({ items => [{ %$legacy, wrap => 1 }, { %$legacy, showBriefly => 1 }, $first] });
is_deeply($menu->{base}{actions}{playShown}{cmd}[2], ['test://1'], 'non-song text and popups are not in the queue');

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

$menu = menu({ items => [$first, $legacy, { name => 'More', url => sub {} }] });
is($menu->{item_loop}[0]{params}{touchToPlay}, '0', 'ineligible list keeps the original root position');

subtest 'a positional tap stays positional when asking before playback' => sub {
	my $original = menu({ items => [$first, $linked] }, defeatDestructiveTouchToPlay => 1);
	my $choices = menu({ items => [$linked, $first] }, %{$original->{item_loop}[0]{playControlParams}});
	is_deeply([map { $_->{actions}{go}{params} } @{$choices->{item_loop}}[0..2]],
		[map { +{ menu => 1, item_id => '12345678.0' } } 1..3],
		'Add, Insert and Play do not adopt the link of the replacement song');
};

subtest 'ask about a linked song when the list cannot be queued directly' => sub {
	my $two = { name => 'Two', type => 'audio', menuLink => 'other:track:2', playall => 1 };
	my $original = menu({ items => [$legacy, $two, $linked] }, defeatDestructiveTouchToPlay => 1);
	my $row = $original->{item_loop}[1];
	my $action = $original->{base}{actions}{$row->{goAction}};
	my %sent = (%{$action->{params}}, %{$row->{$action->{itemsParams}}});

	my $alsoShown = menu({ items => [$first, { %$two, playall => 0 }] }, defeatDestructiveTouchToPlay => 1);
	my $fallback = $alsoShown->{item_loop}[1];
	my $again = menu({ items => [$first, $linked] }, %{$fallback->{playControlParams}});
	is($again->{item_loop}[2]{actions}{go}{params}{link}, 'other:track:2',
		'a song outside the play-all list still keeps its link');

	my $same = menu({ items => [$legacy, $two, $linked] }, %sent);
	is($same->{count}, 3, 'a link alone does not make a URL-less row eligible for positional Play All');

	my $moved = menu({ items => [$two, $linked, $legacy] }, %sent);
	is_deeply($moved->{item_loop}[3]{actions}{go}{params}, { menu => 1, item_id => '12345678', playIndex => 1 },
		'Play All uses the original position, not the new location of the song');
	my $partial = menu({ items => [$legacy, $linked], total => 3 }, xmlbrowserPlayControl => 0);
	is($partial->{count}, 4, 'a linked sibling does not suppress legacy Play All');

	my $custom = menu({ items => [$legacy, $linked], actions => { playall => { command => ['test', 'all'] } } }, %sent);
	is_deeply($custom->{item_loop}[3]{actions}{go}{cmd}, ['test', 'all'], 'keep plugin Play All even if the song disappeared');

	for my $choices ($same, $moved, $custom, menu({ items => [] }, %sent)) {
		is_deeply([map { my $go = $_->{actions}{go}; [@{$go->{cmd}}, $go->{params}{link}] } @{$choices->{item_loop}}[0..2]],
			[map { ['other', 'playlist', $_, 'other:track:2'] } qw(add insert play)],
			'individual actions keep the original link');
	}
};

subtest 'play the tapped occurrence without reopening the list' => sub {
	my $calls = 0;
	my $page = menu(sub {
		my ($client, $callback) = @_;
		$calls++;
		$callback->({ items => $items });
	}, _index => 5, _quantity => 1);

	my $request = tap($page, 0);
	ok($request->isStatusDone && !$request->isValidQuery, 'a tap in a later chunk executes a command');
	is($calls, 1, 'playback does not ask the plugin for the list again');
	is_deeply(\@commands, [
		['playlist', 'loadtracks', 'listref', [qw(test://1 test://2 test://1)], undef, 2],
	], 'load the entire list starting at the second copy of One');
};

subtest 'ask before playing' => sub {
	@commands = ();
	my $page = menu({ items => $items }, defeatDestructiveTouchToPlay => 1);
	my $request = tap($page, 3); # Two, after the heading and unavailable track
	ok($request->isStatusDone && $request->isValidQuery, 'a tap returns a menu');
	is($request->getResult('count'), 4, 'four choices');
	my $choices = $request->getResult('item_loop');
	is_deeply([map { [$_->{text}, $_->{actions}{go}{cmd}] } @$choices], [
		['ADD_TO_END',          ['playlist', 'addtracks',    'listref', ['test://2']]],
		['PLAY_NEXT',           ['playlist', 'inserttracks', 'listref', ['test://2']]],
		['PLAY_THIS_SONG',      ['playlist', 'loadtracks',   'listref', ['test://2']]],
		['JIVE_PLAY_ALL_SONGS', ['playlist', 'loadtracks',   'listref', [qw(test://1 test://2 test://1)], '', 1]],
	], 'single-song actions target Two; play all starts there');

	my $last = tap($page, 4)->getResult('item_loop');
	is_deeply($last->[3]{actions}{go}{cmd},
		['playlist', 'loadtracks', 'listref', [qw(test://1 test://2 test://1)], '', 2],
		'play all remembers which copy of One was tapped');
	is_deeply(\@commands, [], 'asking does not change the queue');
};

subtest 'reject malformed playlist actions' => sub {
	@commands = ();
	my $play = Slim::Control::Request::executeRequest($player, ['playlist', 'playshown', 'test://1']);
	ok($play->isStatusBadParams, 'playshown expects a list, not a string');
	for my $songs ([], [''], [undef], ['test://1', []]) {
		my $bad = Slim::Control::Request::executeRequest($player, ['playlist', 'playshown', $songs]);
		ok($bad->isStatusBadParams, 'reject an empty or malformed song list');
	}
	for my $start ('-1', 'abc', '0.5', '2') {
		my @songs = qw(test://1 test://2);
		my $play = Slim::Control::Request::executeRequest($player, ['playlist', 'playshown', \@songs, "start:$start"]);
		my $ask = Slim::Control::Request::executeRequest($player, ['playlist', 'askshown', "songs:@songs", "start:$start"]);
		ok($play->isStatusBadParams && $ask->isStatusBadParams, "both commands reject start:$start");
	}
	is_deeply(\@commands, [], 'invalid requests leave the queue alone');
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
