package Slim::Music::ContributorPictureScan;

# Logitech Media Server Copyright 2001-2024 Logitech.
# Lyrion Music Server Copyright 2024-2026 Lyrion Community.
# This program is free software; you can redistribute it and/or
# modify it under the terms of the GNU General Public License,
# version 2.

=head1 NAME

Slim::Music::ContributorPictureScan

=head1 DESCRIPTION

L<Slim::Music::ContributorPictureScan>

=cut

use strict;

use File::Basename qw(dirname basename);
use File::Spec::Functions qw(catfile);
use Path::Class;
use Scalar::Util qw(looks_like_number);

use Slim::Music::Import;
use Slim::Utils::Log;
use Slim::Utils::Misc;
use Slim::Utils::Prefs;
use Slim::Utils::Scanner::Local;

my $log = logger('scan.import');
my $scannerLog = logger('scan.scanner');
my $prefs = preferences('server');

my ($dbh, $sth_album_folders, $sth_contributor_picture, $sth_update_contributor_picture, $sth_get_image, $sth_insert_image, @artworkFolders, $specs, @userDefinedRolesToInclude, $i);
my ($ALBUMARTIST_ROLE, $ARTIST_ROLE, $BAND_ROLE);

# when walking up the folder hierarchy, don't go above these folders
my $audioDirs = { map { $_ => 1 } @{Slim::Utils::Misc::getAudioDirs()} };

sub init {
	my $class = shift;

	Slim::Music::Import->addImporter( $class, {
		type   => 'artwork',
		weight => 5,
	} );

	Slim::Music::Import->useImporter($class, !$prefs->get('noContributorPictures'));
}

sub startArtworkScan {
	my $class = shift;

	if ($prefs->get('precacheArtwork')) {
		require Slim::Utils::ImageResizer;
		$specs = join(',', Slim::Music::Artwork::getResizeSpecs());
	}

	$dbh = Slim::Schema->dbh;

	$dbh->do('DROP TABLE IF EXISTS scanned_contributor_pics');
	# cache of the folders we've read and the pictures found in them; a row with an empty name marks a folder
	my $createTemporary = (main::INFOLOG && $scannerLog->is_info) ? '' : 'TEMPORARY';
	$dbh->do("CREATE $createTemporary TABLE scanned_contributor_pics (folder TEXT, name TEXT, file TEXT, PRIMARY KEY (folder, name))");

	$ALBUMARTIST_ROLE = Slim::Schema::Contributor->typeToRole('ALBUMARTIST');
	$ARTIST_ROLE = Slim::Schema::Contributor->typeToRole('ARTIST');
	$BAND_ROLE = Slim::Schema::Contributor->typeToRole('BAND');

	main::INFOLOG && $log->info("Starting contributor portrait scan");

	my $imageFolder = $prefs->get('artfolder');
	if ( $imageFolder && -d $imageFolder ) {
		$class->addArtworkFolder($imageFolder);
	}

	$sth_album_folders = $dbh->prepare_cached(qq{
		SELECT url, contributor_track.role
		FROM tracks
		JOIN contributor_track ON contributor_track.track = tracks.id
		WHERE contributor_track.contributor = ? AND tracks.url LIKE 'file://%'
		GROUP BY album, contributor_track.role
	});

	$sth_contributor_picture = $dbh->prepare_cached(qq{
		SELECT portrait, portraitid
		FROM contributors
		WHERE id = ?
	});

	$sth_update_contributor_picture = $dbh->prepare_cached(qq{
		UPDATE contributors
		SET portrait = ?, portraitid = ?
		WHERE id = ?
	});

	$sth_get_image = $dbh->prepare_cached(q(
		SELECT file
		FROM scanned_contributor_pics
		WHERE folder = ? AND name = ?
	));

	$sth_insert_image = $dbh->prepare_cached(q(
		INSERT OR IGNORE INTO scanned_contributor_pics (folder, name, file)
		VALUES (?, ?, ?)
	));

	my $roles = join( ',', Slim::Utils::Misc::uniq(
		grep {
			my $isNum = looks_like_number($_);
			$isNum || $log->warn("Non-numeric role ID '$_' found when scanning for contributor pictures. Ignoring role.");
			$isNum;
		} map {
			Slim::Schema::Contributor->typeToRole($_)
		# split items, just in case - we've seen them concatenated with a ',' separator for whatever reason
		} map {
			(split ',')
		} Slim::Schema::Contributor->activeContributorRoles(), @userDefinedRolesToInclude
	) );

	my $sql = qq{
		SELECT id, name, portrait, portraitid
		FROM contributors
			LEFT JOIN contributor_album ON contributor_album.contributor = contributors.id
		WHERE contributor_album.role IS NULL OR contributor_album.role IN ($roles)
		GROUP BY contributors.id
	};

	my ($count) = $dbh->selectrow_array( qq{ SELECT COUNT(*) FROM ($sql) } ) || (0);

	$sql =~ s/, portrait, portraitid// if $main::wipe;

	my $sth = $dbh->prepare($sql);
	$sth->execute();

	my $progress = undef;

	if ($count) {
		$progress = Slim::Utils::Progress->new({
			'type'  => 'importer',
			'name'  => 'contributor_picture',
			'total' => $count,
			'bar'   => 1
		});
	}

	while ( _getArtistPhotoURL({
		sth      => $sth,
		count    => $count,
		progress => $progress,
	}) ) {}

	$dbh->do('DROP TABLE IF EXISTS scanned_contributor_pics') unless main::INFOLOG && $scannerLog->is_info;

	main::INFOLOG && $log->info("Finished scan for contributor pictures.");

	Slim::Music::Import->endImporter($class);
}

sub _getArtistPhotoURL {
	my $params = shift;

	my $progress = $params->{progress};

	# get next artist from db
	if ( my $artist = ($params->{sth}->fetchrow_hashref) ) {
		my $img;
		my $candidates = sanitizedNameVariants($artist->{name});

		$artist->{name} = Slim::Utils::Unicode::utf8decode($artist->{name});
		$progress->update( $artist->{name} ) if $progress;
		time() > $i && ($i = time + 5) && Slim::Schema->forceCommit;

		# don't re-evaluate if we already have a portrait
		if (main::SCANNER && !$main::wipe && $artist->{portrait} && $artist->{portraitid}) {
			my $pictureId = Slim::Music::Artwork->generateImageId({
				image => Slim::Utils::Misc::pathFromFileURL($artist->{portrait}),
				url   => $artist->{portrait},
			}) || '';

			# return early if existing image hasn't changed
			if ($pictureId eq $artist->{portraitid}) {
				return 1;
			}
			elsif ($pictureId) {
				$img = Slim::Utils::Misc::pathFromFileURL($artist->{portrait});
			}
		}

		# check if we have a portrait in the artwork folder(s)
		if (!$img && scalar @artworkFolders) {
			main::INFOLOG && $log->is_info && $log->info("Looking for pictures of  " . $artist->{name});

			foreach my $folder (@artworkFolders) {
				$img = imageInFolder($folder, @$candidates);
				last if $img;
			}
		}

		# check if we have a portrait in the album folders (and up)
		if (!$img) {
			$sth_album_folders->execute($artist->{id});

			my $artistsMatcher = join('|', map { quotemeta } @$candidates);
			my $pathMatchRE = qr/$artistsMatcher/i;

			my @albumFolders = Slim::Utils::Misc::uniq( map {
				$_->{path}
			} sort {
				my $aPathMatch = $a->{path} =~ $pathMatchRE;
				my $bPathMatch = $b->{path} =~ $pathMatchRE;

				# prefer those with a path matching the artist name, then by role, then by path
				return -1 if $aPathMatch && !$bPathMatch;
				return 1 if $bPathMatch && !$aPathMatch;

				if ($a->{role} == $b->{role}) {
					return lc($a->{path}) cmp lc($b->{path});
				}

				return -1 if $a->{role} == $ALBUMARTIST_ROLE;
				return  1 if $b->{role} == $ALBUMARTIST_ROLE;
				return -1 if $a->{role} == $ARTIST_ROLE;
				return  1 if $b->{role} == $ARTIST_ROLE;
				return -1 if $a->{role} == $BAND_ROLE;
				return  1 if $b->{role} == $BAND_ROLE;
				return  0;
			} map {
				{
					path => dirname(Slim::Utils::Misc::pathFromFileURL($_->{url})),
					role => $_->{role},
				}
			} @{$sth_album_folders->fetchall_arrayref({})} );

			ALBUMFOLDER: while (my $path = shift @albumFolders) {
				if (_indexFolder($path)) {
					my $dir = Path::Class::dir($path);

					# check parent/grandparent folder, assuming many have a music/artist/album/(CDx) hierarchy
					my $parent = $dir->parent->stringify if !$audioDirs->{$path};
					my $grandparent = $dir->parent->parent->stringify if $parent && !$audioDirs->{$parent};

					foreach ($parent, $path, $grandparent) {
						next if !$_ || $audioDirs->{$_};
						$img = imageInFolder($_, @$candidates, 'artist', 'contributor');
						last ALBUMFOLDER if $img;
					}
				}
			}

			$sth_album_folders->finish;
		}

		if ($img) {
			$img = Slim::Utils::Unicode::utf8encode($img);
			my $url = Slim::Utils::Misc::fileURLFromPath($img);
			my $imgId = Slim::Music::Artwork->generateImageId({
				image => $img,
				url   => $url,
			});

			my $contributorPicture = $dbh->selectrow_arrayref($sth_contributor_picture, undef, $artist->{id});

			if ( $imgId && !($contributorPicture && $contributorPicture->[1] eq $imgId) ) {
				# updated or new portrait
				$sth_update_contributor_picture->execute($url, $imgId, $artist->{id});

				Slim::Utils::ImageResizer->resize($img, "contributor/$imgId/image_", $specs) if $specs;
			}
		}
		else {
			$log->warn("No portrait found for " . $artist->{name});
		}

		return 1;
	}

	if ( $progress ) {
		$progress->final($params->{count});
	}

	return 0;
}

sub addArtworkFolder {
	my ($class, $folder) = @_;

	if (!($folder && -d $folder)) {
		$log->warn("Invalid folder: $folder");
		return;
	}

	@artworkFolders = Slim::Utils::Misc::uniq(@artworkFolders, $folder);
}

sub sanitizedNameVariants {
	my ($name) = @_;

	# Remove wildcards and other stuff potentially conflicting with file system limitations
	# For whatever reason those aren't removed by S::U::Misc::cleanupFilename()
	$name =~ s/[:?*]//g;

	my @candidates = map {
		(
			$_,
			Slim::Utils::Unicode::utf8encode($_),
			Slim::Utils::Text::ignorePunct($_)
		);
	} (Slim::Utils::Misc::cleanupFilename($name), $name);

	push @candidates, Slim::Utils::Unicode::utf8toLatin1Transliterate($candidates[-1]);

	return [ Slim::Utils::Misc::uniq(@candidates) ];
}

sub imageInFolder {
	my ($folder, @names) = @_;

	return unless $folder && @names;

	main::INFOLOG && $log->info("Trying to find artwork in $folder for pictures called " . join(', ', map { "'$_'" } @names));

	$folder = _indexFolder($folder) || return;

	foreach my $name (@names) {
		foreach my $ext ('jpg', 'png', 'jpeg') {
			my $key = _pictureKey(Slim::Utils::Unicode::utf8decode("$name.$ext"));
			my $picture = $dbh->selectrow_arrayref($sth_get_image, undef, $folder, $key);

			return $picture->[0] if $picture;
		}
	}

	return;
}

# Read a folder's pictures into scanned_contributor_pics, unless we've done so before.
# Returns the folder's native path if it exists.
sub _indexFolder {
	my $folder = Slim::Utils::Unicode::encode_locale(shift);

	my $known = $dbh->selectrow_arrayref($sth_get_image, undef, $folder, '');
	return $known->[0] ? $folder : undef if $known;

	my $exists = -d $folder ? 1 : 0;

	if ($exists && opendir(my $dirHandle, $folder)) {
		# sorted, to consistently pick the same file if names only differ in case
		foreach my $item (sort readdir($dirHandle)) {
			next unless $item =~ /\.(?:jpe?g|png)$/i;

			my $file = catfile($folder, $item);
			next unless -f $file;

			$sth_insert_image->execute($folder, _pictureKey(Slim::Utils::Unicode::utf8decode_locale($item)), $file);
		}

		closedir($dirHandle);
	}

	$sth_insert_image->execute($folder, '', $exists);

	return $exists ? $folder : undef;
}

# lookup key ignoring case and Unicode composition (macOS returns decomposed file names)
sub _pictureKey {
	# recomposeUnicode works on UTF-8 bytes, lc on characters
	my $key = Slim::Utils::Unicode::recomposeUnicode(Slim::Utils::Unicode::utf8encode(shift));
	return Slim::Utils::Unicode::utf8encode(lc(Slim::Utils::Unicode::utf8on($key)));
}

# Allow plugins etc. to register roles for which they want pictures to be read during the scan
sub registerRolesToInclude {
	@userDefinedRolesToInclude = Slim::Utils::Misc::uniq(@userDefinedRolesToInclude, @_);
}


=head1 SEE ALSO

L<Slim::Music::Import>

=cut

1;

__END__
