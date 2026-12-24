# Copyright 2026 Lyrion Community.

package Slim::Utils::LRUCache;

use v5.10;
use strict;
use warnings;

use Tie::Cache::LRU;

=head1 NAME

Slim::Utils::LRUCache - A Time-aware Least-Recently Used cache

=head1 SYNOPSIS

    tie my %cache, 'Slim::Utils::LRUCache', $max_size, $max_duration;

=head1 SYNOPSIS

Like Tie::Cache::LRU, but entries older than I<max_duration> seconds will,
when accessed, be treated as absent and removed from the cache.

Default I<max_size> is that of L<Tie::Cache::LRU> (which, at the time of
writing, is 500).  Default I<max_duration> is 86400 (one day).

=cut

sub TIEHASH {
	my $class = shift;
	my $max_size = shift;
	my $max_duration = shift // 86400;

	my $self = bless({}, $class);
	$self->{'lru_object'} = Tie::Cache::LRU->TIEHASH($max_size);
	$self->{'max_duration'} = $max_duration;

	return $self;
}

sub FETCH {
	my $self = shift;
	my $key = shift;

	my $value_time_pair = $self->{'lru_object'}->FETCH($key) // return;

	if ( time() - $value_time_pair->[1] <= $self->{'max_duration'} ) {
		return $value_time_pair->[0];
	}
	else {
		$self->DELETE($key);
		return;
	}
}

sub STORE {
	my $self = shift;
	my $key = shift;
	my $value = shift;

	$self->{'lru_object'}->STORE($key, [$value, time()]);
}

sub DELETE {
	my $self = shift;
	return $self->{'lru_object'}->DELETE(@_)->[0];
}

sub CLEAR {
	my $self = shift;
	$self->{'lru_object'}->CLEAR(@_);
}

sub EXISTS {
	my $self = shift;
	my $key = shift;

	return unless $self->{'lru_object'}->EXISTS($key);

	# Can't call FETCH here, because we don't want to affect the
	# last-used time.
	my $value_time_pair = $self->{'lru_object'}->{'cache'}->[
		$self->{'lru_object'}->{'index'}->{$key}
	]->[1];

	if ( time() - $value_time_pair->[1] <= $self->{'max_duration'} ) {
		return !!1;
	}
	else {
		$self->DELETE($key);
		return !!0;
	}
}

sub FIRSTKEY {
	my $self = shift;
	$self->{'lru_object'}->FIRSTKEY(@_);
}

sub NEXTKEY {
	my $self = shift;
	$self->{'lru_object'}->NEXTKEY(@_);
}

sub max_size {
	my $self = shift;
	return $self->{'lru_object'}->max_size(@_);
}

sub curr_size {
	my $self = shift;
	return $self->{'lru_object'}->curr_size();
}

sub max_duration {
	my $self = shift;
	if ( defined(my $new_duration = shift) ) {
		$self->{'max_duration'} = $new_duration;
		return !!1
	}
	else {
		return $self->{'max_duration'};
	}
}

!!1;

__END__

=head1 LICENSE

This file is part of Lyrion Music Server.

Lyrion Music Server is free software: you can redistribute it and/or
modify it under the terms of the GNU General Public License as
published by the Free Software Foundation, version 2.

Lyrion Music Server is distributed in the hope that it will be useful,
but WITHOUT ANY WARRANTY; without even the implied warranty of
MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the GNU
General Public License for more details.

You should have received a copy of the GNU General Public License
along with Lyrion Music Server. If not, see
L<https://www.gnu.org/licenses/>.
