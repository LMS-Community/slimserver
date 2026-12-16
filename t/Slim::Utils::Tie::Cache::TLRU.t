#!/usr/bin/perl

# Copyright 2026 Lyrion Community.

# This file is part of Lyrion Music Server.
#
# Lyrion Music Server is free software: you can redistribute it and/or
# modify it under the terms of the GNU General Public License as
# published by the Free Software Foundation, version 2.
#
# Lyrion Music Server is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the GNU
# General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with Lyrion Music Server. If not, see
# L<https://www.gnu.org/licenses/>.

use v5.10;
use strict;
use warnings;

use Test::More tests => 91;

use lib '.';
use_ok 'Slim::Utils::LRUCache';

{
    my $default_o = tie my %default, 'Slim::Utils::LRUCache';
    isa_ok($default_o, 'Slim::Utils::LRUCache');
    isa_ok(tied(%default), 'Slim::Utils::LRUCache');

    is($default_o->max_size(), 500, 'maximum size');
    is($default_o->curr_size(), 0, 'current size');
    is($default_o->max_duration(), 86400, 'maximum duration');
    ok($default_o->max_duration(86401, 'change maximum duration'));
    is($default_o->max_duration(), 86401, 'maximum duration');

    foreach my $key ( 'a'..'z' ) {
        $default{$key} = uc($key);
    }

    is($default_o->curr_size(), 26, 'current size');
    is_deeply([keys(%default)], [reverse('a'..'z')],
              'keys in order before access');
    is($default{'a'}, 'A', 'has item');
    is_deeply([keys(%default)], ['a', reverse('b'..'z')],
              'keys in order after access');
    $default{'b'} .= ' again';
    is($default{'b'}, 'B again', 'updated item');
    is_deeply([keys(%default)], ['b', 'a', reverse('c'..'z')],
              'keys in order after update');
    ok(exists($default{'c'}), 'item exists');
    ok(! exists($default{'?'}), 'item does not exist');
    is(delete($default{'z'}), 'Z', 'deleting');
    is($default{'z'}, undef, 'does not have');
    ok(! exists($default{'z'}), 'deleted');
    is($default_o->curr_size(), 25, 'current size');
}

{
    my $small_o = tie my %small, 'Slim::Utils::LRUCache', 13;
    isa_ok($small_o, 'Slim::Utils::LRUCache');
    isa_ok(tied(%small), 'Slim::Utils::LRUCache');

    is($small_o->max_size(), 13, 'maximum size');
    is($small_o->curr_size(), 0, 'current size');
    is($small_o->max_duration(), 86400, 'maximum duration');
    ok($small_o->max_duration(86401, 'change maximum duration'));
    is($small_o->max_duration(), 86401, 'maximum duration');

    foreach my $key ( 'a'..'z' ) {
        $small{$key} = uc($key);
    }

    is($small_o->curr_size(), 13, 'current size');
    is_deeply([keys(%small)], [reverse('n'..'z')],
              'keys in order before access');
    is($small{'a'}, undef, 'evicted item');
    is($small{'n'}, 'N', 'has item');
    is_deeply([keys(%small)], ['n', reverse('o'..'z')],
              'keys in order after access');
    $small{'o'} .= ' again';
    is($small{'o'}, 'O again', 'updated item');
    is_deeply([keys(%small)], ['o', 'n', reverse('p'..'z')],
              'keys in order after update');
    ok(exists($small{'p'}), 'item exists');
    ok(! exists($small{'?'}), 'item does not exist');
    is(delete($small{'z'}), 'Z', 'deleting');
    is($small{'z'}, undef, 'does not have');
    ok(! exists($small{'z'}), 'deleted');
    is($small_o->curr_size(), 12, 'current size');
}

{
    my $brief_o = tie my %brief, 'Slim::Utils::LRUCache', undef, 4;
    isa_ok($brief_o, 'Slim::Utils::LRUCache');
    isa_ok(tied(%brief), 'Slim::Utils::LRUCache');

    is($brief_o->max_size(), 500, 'maximum size');
    is($brief_o->curr_size(), 0, 'current size');
    is($brief_o->max_duration(), 4, 'maximum duration');
    ok($brief_o->max_duration(3, 'change maximum duration'));
    is($brief_o->max_duration(), 3, 'maximum duration');

    foreach my $key ( 'a'..'z' ) {
        $brief{$key} = uc($key);
    }

    is($brief_o->curr_size(), 26, 'current size');
    is_deeply([keys(%brief)], [reverse('a'..'z')],
              'keys in order before access');
    is($brief{'a'}, 'A', 'has item');
    is_deeply([keys(%brief)], ['a', reverse('b'..'z')],
              'keys in order after access');
    is(delete($brief{'z'}), 'Z', 'deleting');
    is($brief{'z'}, undef, 'does not have');
    ok(! exists($brief{'z'}), 'deleted');
    is($brief_o->curr_size(), 25, 'current size');

    sleep 2;
    $brief{'b'} .= ' again';
    is($brief{'b'}, 'B again', 'updated item');
    ok(exists($brief{'c'}), 'item exists');
    ok(! exists($brief{'?'}), 'item does not exist');
    is_deeply([keys(%brief)], ['b', 'a', reverse('c'..'y')],
              'keys in order after access');

    sleep 2;
    is($brief{'b'}, 'B again', 'retained item');
    is($brief{'c'}, undef, 'expired item');
    ok(! exists($brief{'c'}), 'expired item does not exist');
    ok(! exists($brief{'d'}), 'expired item does not exist');
    is($brief{'d'}, undef, 'expired item');
    is($brief_o->curr_size(), 23, 'current size');
}

{
    my $both_o = tie my %both, 'Slim::Utils::LRUCache', 13, 4;
    isa_ok($both_o, 'Slim::Utils::LRUCache');
    isa_ok(tied(%both), 'Slim::Utils::LRUCache');

    is($both_o->max_size(), 13, 'maximum size');
    is($both_o->curr_size(), 0, 'current size');
    is($both_o->max_duration(), 4, 'maximum duration');
    ok($both_o->max_duration(3, 'change maximum duration'));
    is($both_o->max_duration(), 3, 'maximum duration');

    foreach my $key ( 'a'..'z' ) {
        $both{$key} = uc($key);
    }

    is($both_o->curr_size(), 13, 'current size');
    is_deeply([keys(%both)], [reverse('n'..'z')],
              'keys in order before access');
    is($both{'a'}, undef, 'evicted item');
    is($both{'n'}, 'N', 'has item');
    is_deeply([keys(%both)], ['n', reverse('o'..'z')],
              'keys in order after access');
    is(delete($both{'z'}), 'Z', 'deleting');
    is($both{'z'}, undef, 'does not have');
    ok(! exists($both{'z'}), 'deleted');
    is($both_o->curr_size(), 12, 'current size');

    sleep 2;
    $both{'o'} .= ' again';
    is($both{'o'}, 'O again', 'updated item');
    ok(exists($both{'p'}), 'item exists');
    ok(! exists($both{'?'}), 'item does not exist');
    is_deeply([keys(%both)], ['o', 'n', reverse('p'..'y')],
              'keys in order after update');

    sleep 2;
    is($both{'o'}, 'O again', 'retained item');
    is($both{'p'}, undef, 'expired item');
    ok(! exists($both{'p'}), 'expired item does not exist');
    ok(! exists($both{'q'}), 'expired item does not exist');
    is($both{'q'}, undef, 'expired item');
    is($both_o->curr_size(), 10, 'current size');
}
