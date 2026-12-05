package Net::Eboks::DigitalPost;

# Read-only access to Digital Post ("Post fra det offentlige"): letters from
# public authorities such as the municipality (kommune) or Skat. These are not
# in the e-Boks mail API that Net::Eboks uses. The e-Boks app fetches them
# separately from the state's Digital Post API (gateway.digitalpost.dk).
#
# The login is the Digital Post OAuth token that eboks-auth-mitid receives
# during the MitID login and stores in ~/.eboks/digitalpost.json. Its refresh
# token renews the 20-minute access token without MitID.

use strict;
use warnings;
use Encode qw(encode);
use DateTime;
use HTTP::Request;
use HTTP::Request::Common ();
use JSON::PP ();
use MIME::Entity;
use File::Basename qw(dirname);
use File::Path qw(make_path);
use IO::Lambda qw(:all);
use IO::Lambda::HTTP::UserAgent;
use Net::Eboks;

our $API      = 'https://gateway.digitalpost.dk/apis/v1';
our $TOKEN    = 'https://digitalpost.dk/auth/oauth/token';
our $CLIENT   = 'e-boks-mobile';
our $PAGESIZE = 100;

# the e-Boks app's public client id and secret, as in eboks-auth-mitid
sub client_auth { 'ZS1ib2tzLW1vYmls' . 'ZTp5MHZLUktvVnZx' . 'TyVOM0hCREswVDVi' . 'Ynpxb19lWnNJMA==' }

sub default_file
{
	return $ENV{EBOKS_DIGITALPOST} if defined $ENV{EBOKS_DIGITALPOST};
	return (($ENV{HOME} // $ENV{USERPROFILE} // '.') . '/.eboks/digitalpost.json');
}

sub new
{
	my ( $class, %opts ) = @_;
	return bless {
		file   => default_file(),
		from   => $ENV{MAILFROM} // 'noreply@digitalpost.dk',
		access => undef,
		json   => JSON::PP->new->utf8->canonical,
		ua     => IO::Lambda::HTTP::UserAgent->new,
		%opts,
	}, $class;
}

sub has_login { -f $_[0]->{file} }

sub load_tokens
{
	my $self = shift;
	open my $fh, '<', $self->{file} or return undef, "no Digital Post login in $self->{file}; run eboks-auth-mitid";
	local $/;
	my $t = eval { $self->{json}->decode(<$fh>) };
	return undef, "$self->{file} is not a Digital Post login" unless $t && $t->{refresh_token};
	return $t;
}

# Stores the token response privately (mode 0600). Also used by eboks-auth-mitid.
sub save_tokens
{
	my ( $self, $tokens ) = @_;
	my $file = $self->{file};
	make_path(dirname($file), { mode => 0700 }) unless -d dirname($file);
	my $old = umask 077;
	my $ok = open my $fh, '>', "$file.part";
	if ($ok) {
		print $fh $self->{json}->encode({ %$tokens, saved_at => time });
		$ok = close $fh;
		chmod 0600, "$file.part";
		$ok &&= rename "$file.part", $file;
	}
	umask $old;
	return $ok ? 1 : (undef, "cannot write $file: $!");
}

sub fetch
{
	my ( $self, $req, $callback ) = @_;
	return lambda {
		context $self->{ua}->request($req);
	tail {
		my $resp = shift;
		return undef, $resp unless ref $resp;
		return undef, $resp->status_line unless $resp->is_success;
		return $callback->($resp);
	}};
}

# Renews the access token. Must be called (and waited for) before the other calls.
sub renew
{
	my $self = shift;
	my ( $tokens, $error ) = $self->load_tokens;
	return lambda { undef, $error } unless $tokens;

	my $req = HTTP::Request::Common::POST( $TOKEN, [
			grant_type    => 'refresh_token',
			refresh_token => $tokens->{refresh_token},
			client_id     => $CLIENT,
		],
		Authorization => 'Basic ' . client_auth(),
	);
	return lambda {
		context $self->{ua}->request($req);
	tail {
		my $resp = shift;
		return undef, $resp unless ref $resp;
		unless ( $resp->is_success ) {
			return undef, "the Digital Post login has expired; run eboks-auth-mitid again"
				if $resp->code =~ /^40[01]$/;
			return undef, $resp->status_line;
		}
		my $new = eval { $self->{json}->decode( $resp->content ) };
		return undef, "bad answer from Digital Post" unless $new && $new->{access_token};
		$new->{refresh_token} //= $tokens->{refresh_token};   # it does not rotate
		$self->save_tokens($new);
		$self->{access} = $new->{access_token};
		return 1;
	}};
}

sub get
{
	my ( $self, $path, $raw ) = @_;
	my $req = HTTP::Request->new( GET => "$API$path", [
		Authorization => "Bearer " . ($self->{access} // ''),
		Accept        => ($raw ? '*/*' : 'application/json'),
	]);
	return $self->fetch( $req, sub {
		my $resp = shift;
		return $resp->content if $raw;
		my $json = eval { $self->{json}->decode( $resp->content ) };
		return $json ? $json : (undef, "bad JSON from Digital Post");
	});
}

sub mailboxes { $_[0]->get('/mailboxes/') }
sub folders   { $_[0]->get("/mailboxes/$_[1]/folders/?size=1000") }
sub message   { $_[0]->get("/mailboxes/$_[1]/messages/$_[2]") }

sub messages
{
	my ( $self, $mailbox, $page, $size ) = @_;
	$page //= 0;
	$size //= $PAGESIZE;
	return $self->get("/mailboxes/$mailbox/messages/?page=$page&size=$size&sortFields=receivedDateTime:desc");
}

sub content
{
	my ( $self, $mailbox, $id, $document, $file ) = @_;
	return $self->get("/mailboxes/$mailbox/messages/$id/documents/$document/files/$file/content", 1);
}

# Lists received letters in one mailbox, skipping sent, draft and deleted ones.
sub list_mailbox
{
	my ( $self, $box, %opt ) = @_;
	my $max = $opt{max_pages} // 10;
	my ( %skip, @ret, $page );
	return lambda {
		context $self->folders($box);
	tail {
		my ( $folders, $error ) = @_;
		return undef, $error unless $folders;
		for ( @{ $folders->{folders} // [] } ) {
			$skip{$_->{id}} = 1 if ( $_->{folderType} // '' ) =~ /^(SENT|DRAFTS|DELETED)$/;
		}
		$page = 0;
		context $self->messages($box, $page);
	tail {
		my ( $list, $error ) = @_;
		return undef, $error unless $list;
		my @msgs = @{ $list->{messages} // [] };
		for (@msgs) {
			next unless $_->{receivedDateTime};                  # written by you
			next if $_->{folderId} && $skip{ $_->{folderId} };
			$_->{mailboxId} //= $box;
			push @ret, $_;
		}
		return \@ret unless @msgs == $PAGESIZE && ++$page < $max;
		context $self->messages($box, $page);
		again;
	}}};
}

# Lists received letters in all mailboxes: yours, then those of organisations
# you represent. Returns an array of message hashes, each with a 'mailboxId'.
sub list_all_messages
{
	my ( $self, %opt ) = @_;
	my ( @boxes, @ret );
	return lambda {
		context $self->mailboxes;
	tail {
		my ( $mb, $error ) = @_;
		return undef, $error unless $mb;
		@boxes = map { $_->{id} }
			sort { ( ( $a->{ownerType} // '' ) eq 'CITIZEN' ? 0 : 1 ) <=> ( ( $b->{ownerType} // '' ) eq 'CITIZEN' ? 0 : 1 ) }
			@{ $mb->{mailboxes} // [] };
		return \@ret unless @boxes;
		context $self->list_mailbox( shift(@boxes), %opt );
	tail {
		my ( $list, $error ) = @_;
		return undef, $error unless $list;
		push @ret, @$list;
		return \@ret unless @boxes;
		context $self->list_mailbox( shift(@boxes), %opt );
		again;
	}}};
}

# Fetches a letter with all its files.
# Returns { message => ..., files => [ [ file info, bytes ], ... ] }.
sub fetch_message_and_files
{
	my ( $self, $msg ) = @_;
	my $mb = $msg->{mailboxId};
	my ( $full, @todo, @files );
	return lambda {
		context $self->message( $mb, $msg->{id} );
	tail {
		( $full, my $error ) = @_;
		return undef, $error unless $full;
		for my $doc ( @{ $full->{documents} // [] } ) {
			push @todo, [ $doc, $_ ] for @{ $doc->{files} // [] };
		}
		return { message => $full, files => \@files } unless @todo;
		context $self->content( $mb, $full->{id}, $todo[0][0]{id}, $todo[0][1]{id} );
	tail {
		my ( $bytes, $error ) = @_;
		return undef, $error unless defined $bytes;
		my ( $doc, $file ) = @{ shift @todo };
		push @files, [ { %$file, documentLabel => $doc->{label} }, $bytes ];
		return { message => $full, files => \@files } unless @todo;
		context $self->content( $mb, $full->{id}, $todo[0][0]{id}, $todo[0][1]{id} );
		again;
	}}};
}

sub filename
{
	my ( $self, $file ) = @_;
	my $fn = $file->{filename};
	return $fn if defined $fn && length $fn;
	my $ext = ( $file->{encodingFormat} // '' ) =~ m{/(pdf|html|xml|plain)} ? $1 : 'bin';
	$ext = 'txt' if $ext eq 'plain';
	return ( $file->{documentLabel} // 'document' ) . ".$ext";
}

# Same mbox-style output as Net::Eboks::assemble_mail.
sub assemble_mail
{
	my ( $self, %opt ) = @_;
	my $msg    = $opt{message};
	my $sender = $msg->{sender}->{label} // 'unknown';

	my $date;
	if ( ( $msg->{receivedDateTime} // '' ) =~ /^(\d{4})-(\d{2})-(\d{2})T(\d\d):(\d\d):(\d\d)/ ) {
		$date = DateTime->new( year => $1, month => $2, day => $3, hour => $4, minute => $5, second => $6 );
	} else {
		$date = DateTime->now;
	}

	my $text = "Digital Post from $sender";
	$text .= "\nReply by: $msg->{replyByDateTime}" if $msg->{replyByDateTime};

	my $mail = MIME::Entity->build(
		From          => $opt{from} // ( Net::Eboks::safe_encode('MIME-Q', $sender) . " <$self->{from}>" ),
		To            => $opt{to}   // ( ( $ENV{USER} // 'you' ) . '@localhost' ),
		Subject       => Net::Eboks::safe_encode('MIME-Header', $msg->{label} // 'Digital Post'),
		Data          => encode('utf-8', $text),
		Date          => $date->strftime('%a, %d %b %Y %H:%M:%S %z'),
		Charset       => 'utf-8',
		Encoding      => 'quoted-printable',
		'X-Net-Eboks' => "v/$Net::Eboks::VERSION",
		'X-Net-Eboks-DigitalPost' => $msg->{id},
	);

	for ( @{ $opt{files} // [] } ) {
		my ( $file, $body ) = @$_;
		my $fn = $self->filename($file);
		Encode::_utf8_off($body);
		my $entity = $mail->attach(
			Type     => $file->{encodingFormat} // 'application/octet-stream',
			Encoding => 'base64',
			Data     => $body,
			Filename => $fn,
		);
		next unless $fn =~ m/[^\x00-\x80]/;
		$fn = Encode::encode('MIME-B', $fn);
		for ( 'Content-disposition', 'Content-type' ) {
			my $v = $entity->head->get($_);
			$v =~ s/name="(.*)"/name="$fn"/;
			$entity->head->replace($_, $v);
		}
	}

	return 'From noreply@localhost ' . $date->strftime('%a %b %d %H:%M:%S %Y') . "\n" . $mail->stringify;
}

1;

=pod

=head1 NAME

Net::Eboks::DigitalPost - read-only access to Digital Post from public authorities

=head1 SYNOPSIS

	my $dp = Net::Eboks::DigitalPost->new;
	my ($ok, $error) = $dp->renew->wait;
	my ($list) = $dp->list_all_messages->wait;
	my ($letter) = $dp->fetch_message_and_files($list->[0])->wait;
	print $dp->assemble_mail(%$letter);

=head1 DESCRIPTION

Letters from public authorities (kommune, Skat and so on) are not in the
e-Boks mail API that Net::Eboks uses. The e-Boks app fetches them separately
from the state's Digital Post API, so Net::Eboks cannot see them.
This module reads them from the Digital Post API with the login that
C<eboks-auth-mitid> stores in F<~/.eboks/digitalpost.json> (or
C<$ENV{EBOKS_DIGITALPOST}>). Reading does not mark letters as read.

=cut
