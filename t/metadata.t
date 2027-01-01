#!/usr/bin/perl

# Run from the server directory: perl t/metadata.t
# Use the real menu and queue serializers, without a running server or a music service.

use strict;
use warnings;
use FindBin qw($Bin);
use Test::More;
use lib "$Bin/..", "$Bin/../lib";
BEGIN { push @INC, "$Bin/../CPAN" }

BEGIN {
	no strict 'refs';
	*{"main::$_"} = sub () { 0 } for qw(DEBUGLOG INFOLOG ISWINDOWS ISMAC SCANNER STATISTICS WEBUI);
	$INC{"Slim/$_.pm"} = 1 for qw(
		Control/Request Formats/XML Music/TitleFormatter Music/VirtualLibraries
		Utils/Alarm Utils/Cache Utils/Log Utils/Misc Utils/Prefs Utils/Strings
		Utils/Text Utils/Unicode Web/ImageProxy
	);
	sub Slim::Utils::Misc::import { }
	sub Slim::Utils::Strings::import { }
	sub Slim::Utils::Log::import { *{caller() . '::logger'} = sub {} }
	sub Slim::Utils::Prefs::import { *{caller() . '::preferences'} = sub { 'Prefs' } }
	sub Slim::Web::ImageProxy::import { *{caller() . '::proxiedImage'} = sub { "proxy:$_[0]" } }
}

require Slim::Control::XMLBrowser;
require Slim::Control::Queries;

my $album = { title => 'Cunningham Bird', link => 'test:album:1' };
my $cover = 'https://example.com/cover.jpg';
my $details = { %$album, image => $cover, year => 2024, custom => { liked => 1 } };
my $song = {
	title => 'Crystal', link => 'test:track:2', album => $album,
	artists => [
		{ title => 'Andrew Bird', link => 'test:artist:3' },
		{ title => 'Madison Cunningham', link => 'test:artist:4' },
	],
};
my $albumPage = sub {
	$_[1]->({ metadata => $details, items => [
		{ type => 'audio', name => 'Crystal', url => 'test://2', metadata => $song },
	] });
};

my $expected = { %$details, image => "proxy:$cover" };
my $direct = menu($albumPage);
is($direct->{title}, 'Cunningham Bird', 'a page without a name uses its metadata title');
is_deeply($direct->{metadata}, $expected, 'proxy the page image and pass on plugin-specific fields');
is($details->{image}, $cover, 'the plugin keeps the original URL');
is_deeply($direct->{item_loop}[0]{metadata}, $song, 'a song row has its album and both artists');

my $albums = { items => [
	{ name => 'Cunningham Bird', metadata => $album, url => $albumPage },
	{ name => 'More', url => sub {} },
] };
my $list = menu($albums);
ok(!exists $list->{metadata}, 'no metadata added to an ordinary menu');
ok(!exists $list->{item_loop}[1]{metadata}, 'no metadata added to an ordinary row');
my $opened = menu($albums, %{$list->{item_loop}[0]{actions}{go}{params}});
is_deeply($opened->{metadata}, $expected, 'the same page details when opened from a row');
is_deeply(menu($albums)->{item_loop}[0]{metadata}, { title => 'Cunningham Bird', link => 'test:album:1' },
	'going back still shows the short description');

my $cliMenu = items($albumPage, 'CLI', menu => 1);
is($cliMenu->{title}, 'Cunningham Bird', 'the text CLI still gets the page title');
ok(!exists $cliMenu->{metadata}, 'no page metadata hash in a text CLI menu');
ok(!exists $cliMenu->{item_loop}[0]{metadata}, 'no row metadata hash in a text CLI menu');

my $audio = items($albumPage, 'CLI', item_id => 0)->{loop_loop}[0];
is($audio->{name}, 'Crystal', 'the text CLI still gets the selected song');
ok(!exists $audio->{metadata}, 'no metadata hash in the text CLI for a single song');
is_deeply(items($albumPage, 'JSONRPC', item_id => 0)->{loop_loop}[0]{metadata}, $song,
	'JSON clients can still read the metadata of a single song');

# With a description, opening the row without menu returns the item's fields.
for my $source (qw(CLI JSONRPC)) {
	my $feed = { items => [
		{ name => 'Album', type => 'link', url => $albumPage, description => 'A duet' },
	] };
	my $item = items($feed, $source, item_id => 0)->{loop_loop}[0];
	is($item->{description}, 'A duet', "$source gets the item description");
	ok(!exists $item->{pageMetadata}, "$source does not expose the internal pageMetadata field");
}

# Older plugins may already use the key for something other than a dictionary.
my $legacy = sub { $_[1]->({ metadata => 'private', items => [{ name => 'More' }] }) };
is(menu($legacy, title => 'Albums')->{title}, 'Albums', 'non-hash metadata leaves the title fallback alone');
my $named = menu({ name => 'Albums', metadata => ['private'], items => [
	{ name => 'More', metadata => 'private' },
] });
ok(!exists $named->{metadata}, 'non-hash page metadata is not exposed');
ok(!exists $named->{item_loop}[0]{metadata}, 'non-hash row metadata is not exposed');

my $remote = { title => 'Crystal', metadata => $song };
my $plain = { id => 2, title => 'Crystal', url => 'test://2', 'playlist index' => 0 };
is_deeply(queued('JSONRPC', 'u5'), { %$plain, metadata => $song }, 'tag 5 adds the same metadata in the queue');
is_deeply(queued('JSONRPC', 'u'), $plain, 'other tags do not include metadata');
is_deeply(queued('CLI', 'u5'), $plain, 'the text CLI never gets a hash reference');
$remote->{metadata} = ['private'];
is_deeply(queued('JSONRPC', 'u5'), $plain, 'non-hash track metadata is not exposed');
delete $remote->{metadata};
is_deeply(queued('JSONRPC', 'u5'), $plain, 'older handlers can ignore tag 5');

done_testing();

sub menu {
	my ($feed, %params) = @_;
	return items($feed, 'JSONRPC', menu => 1, %params);
}

sub items {
	my ($feed, $source, %params) = @_;
	my $request = bless { source => $source, params => { _index => 0, _quantity => 100, %params } }, 'Request';
	Slim::Control::XMLBrowser::cliQuery('test', $feed, $request);
	return $request->{result};
}

sub queued {
	my ($source, $tags) = @_;
	my $request = bless { source => $source }, 'Request';
	Slim::Control::Queries::_addSong($request, 'playlist_loop', 0, 'test://2', $tags,
		'playlist index', 0, $source eq 'JSONRPC');
	return $request->{result}{playlist_loop}[0];
}

sub Slim::Schema::libraryObjectForUrl { bless {}, 'Track' }
sub Track::id { 2 }
sub Track::url { 'test://2' }
sub Track::remote { 1 }
sub Slim::Player::ProtocolHandlers::handlerForURL { 'Handler' }
sub Handler::getMetadataFor { $remote }

sub Prefs::get { return { titleFormat => [''], titleFormatWeb => 0 }->{$_[1]} }
sub Slim::Utils::Misc::createUUID { '12345678' }
sub Slim::Utils::Cache::new { 'Cache' }
sub Cache::set { }

sub Request::source { $_[0]{source} }
sub Request::client { undef }
sub Request::isNotQuery { 0 }
sub Request::isQuery { $_[1][1][0] eq 'items' }
sub Request::getParam { $_[0]{params}{$_[1]} }
sub Request::getParamsCopy { +{ %{$_[0]{params}} } }
sub Request::getRequestCount { 2 }
sub Request::getRequest { (qw(test items))[$_[1]] }
sub Request::normalize { (1, $_[1], $_[3] - 1) }
sub Request::string { $_[1] }
sub Request::setStatusProcessing { }
sub Request::setStatusDone { }
sub Request::addResult { $_[0]{result}{$_[1]} = $_[2] }
sub Request::getResult { $_[0]{result}{$_[1]} }
sub Request::setResultLoopHash { $_[0]{result}{$_[1]}[$_[2]] = $_[3] }
sub Request::addResultLoop { $_[0]{result}{$_[1]}[$_[2]]{$_[3]} = $_[4] }
