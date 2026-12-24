package Net::Eboks::DigitalPost;

# Read-only access to Digital Post ("Post fra det offentlige"): letters from
# public authorities such as the municipality (kommune) or Skat. These are not
# in the e-Boks mail API that Net::Eboks uses. The e-Boks app fetches them
# separately from the state's Digital Post API (gateway.digitalpost.dk).
#
# The login is the Digital Post OAuth token that eboks-auth-mitid receives
# during the MitID login. It is stored per user (CPR number) in
# ~/.eboks/digitalpost/<user>.json. Its refresh token renews the 20-minute
# access token without MitID; eboks-renew-digitalpost keeps it alive from cron.

use strict;
use warnings;
use Encode qw(encode);
use HTTP::Request;
use HTTP::Request::Common ();
use JSON::PP ();
use File::Basename qw(dirname);
use File::Path qw(make_path);
use IO::Lambda qw(:all);
use IO::Lambda::HTTP::UserAgent;
use Net::Eboks;

our $API      = 'https://gateway.digitalpost.dk/apis/v1';
our $TOKEN    = 'https://digitalpost.dk/auth/oauth/token';
our $CLIENT   = 'e-boks-mobile';
our $PAGESIZE = 100;

# the e-Boks app's public client id and secret
sub client_auth { 'ZS1ib2tzLW1vYmls' . 'ZTp5MHZLUktvVnZx' . 'TyVOM0hCREswVDVi' . 'Ynpxb19lWnNJMA==' }

# The first token request, with the code that the MitID login returns.
# Used by eboks-auth-mitid.
sub authorization_code_request
{
	my ( $redirect_uri, $code, $code_verifier ) = @_;
	return HTTP::Request::Common::POST(
		"$TOKEN?".
			'grant_type=authorization_code&'.
			"redirect_uri=$redirect_uri&".
			"client_id=$CLIENT&".
			"code=$code&".
			"code_verifier=$code_verifier",
		Authorization => 'Basic ' . client_auth(),
	);
}

sub refresh_request
{
	my $refresh_token = shift;
	return HTTP::Request::Common::POST( $TOKEN, [
			grant_type    => 'refresh_token',
			refresh_token => $refresh_token,
			client_id     => $CLIENT,
		],
		Authorization => 'Basic ' . client_auth(),
	);
}

# The directory with the logins, one file per user
sub default_home
{
	return $ENV{EBOKS_DIGITALPOST} if defined $ENV{EBOKS_DIGITALPOST};
	return (($ENV{HOME} // $ENV{USERPROFILE} // '.') . '/.eboks/digitalpost');
}

# Users that have a login in the directory
sub list_users
{
	my $home = shift // default_home();
	return sort map { m[([^/\\]+)\.json$] ? $1 : () } glob("$home/*.json");
}

sub new
{
	my ( $class, %opts ) = @_;
	my $self = bless {
		home   => default_home(),
		user   => 'default',
		from   => $ENV{MAILFROM} // 'noreply@digitalpost.dk',
		access => undef,
		json   => JSON::PP->new->utf8->canonical,
		ua     => IO::Lambda::HTTP::UserAgent->new,
		%opts,
	}, $class;
	$self->{user} =~ s/[^\w\.\-]//g;
	$self->{file} //= "$self->{home}/$self->{user}.json";
	return $self;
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
		print $fh $self->{json}->encode({ saved_at => time, %$tokens });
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
# Returns 1, or undef, the error and whether the login has expired.
sub renew
{
	my $self = shift;
	my ( $tokens, $error ) = $self->load_tokens;
	return lambda { undef, $error } unless $tokens;

	my $req = refresh_request( $tokens->{refresh_token} );
	return lambda {
		context $self->{ua}->request($req);
	tail {
		my $resp = shift;
		return undef, $resp unless ref $resp;
		unless ( $resp->is_success ) {
			return undef, "the Digital Post login has expired; run eboks-auth-mitid again", 1
				if $resp->code =~ /^40[01]$/;
			return undef, $resp->status_line;
		}
		my $new = eval { $self->{json}->decode( $resp->content ) };
		return undef, "bad answer from Digital Post" unless $new && $new->{access_token};
		$new->{refresh_token} //= $tokens->{refresh_token};   # it does not rotate
		my ( $ok, $error ) = $self->save_tokens($new);
		warn "$error\n" unless $ok;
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

# Fetches a letter with all its files, like Net::Eboks::fetch_message_and_attachments.
# Returns { message => ..., attachments => [ [ file info, bytes ], ... ] }.
sub fetch_message_and_attachments
{
	my ( $self, $msg ) = @_;
	my $mb = $msg->{mailboxId};
	my ( $full, @todo, @attachments );
	return lambda {
		context $self->message( $mb, $msg->{id} );
	tail {
		( $full, my $error ) = @_;
		return undef, $error unless $full;
		for my $doc ( @{ $full->{documents} // [] } ) {
			push @todo, [ $doc, $_ ] for @{ $doc->{files} // [] };
		}
		return { message => $full, attachments => \@attachments } unless @todo;
		context $self->content( $mb, $full->{id}, $todo[0][0]{id}, $todo[0][1]{id} );
	tail {
		my ( $bytes, $error ) = @_;
		return undef, $error unless defined $bytes;
		my ( $doc, $file ) = @{ shift @todo };
		push @attachments, [ { %$file, documentLabel => $doc->{label} }, $bytes ];
		return { message => $full, attachments => \@attachments } unless @todo;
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

	my $text = "Digital Post from $sender";
	$text .= "\nReply by: $msg->{replyByDateTime}" if $msg->{replyByDateTime};

	return Net::Eboks::build_mail(
		from    => $opt{from} // ( Net::Eboks::safe_encode('MIME-Q', $sender) . " <$self->{from}>" ),
		to      => $opt{to}   // ( Net::Eboks::safe_encode('MIME-Q', ($self->{uname} // $self->{user})) . ' <' . ( $ENV{USER} // 'you' ) . '@localhost>' ),
		subject => Net::Eboks::safe_encode('MIME-Header', $msg->{label} // 'Digital Post'),
		data    => encode('utf-8', $text),
		date    => Net::Eboks::parse_date( $msg->{receivedDateTime} ),
		headers => [ 'X-Net-Eboks-DigitalPost' => $msg->{id} ],
		files   => [ map { [
			$_->[0]->{encodingFormat} // 'application/octet-stream',
			$self->filename( $_->[0] ),
			$_->[1],
		] } @{ $opt{attachments} // [] } ],
	);
}

1;

=pod

=head1 NAME

Net::Eboks::DigitalPost - read-only access to Digital Post from public authorities

=head1 SYNOPSIS

	my $dp = Net::Eboks::DigitalPost->new( user => $cpr );
	my ($ok, $error) = $dp->renew->wait;
	my ($list) = $dp->list_all_messages->wait;
	my ($letter) = $dp->fetch_message_and_attachments($list->[0])->wait;
	print $dp->assemble_mail(%$letter);

=head1 DESCRIPTION

Letters from public authorities (kommune, Skat and so on) are not in the
e-Boks mail API that Net::Eboks uses. The e-Boks app fetches them separately
from the state's Digital Post API, so Net::Eboks cannot see them.
This module reads them from the Digital Post API with the login that
C<eboks-auth-mitid> stores per user (CPR number) in
F<~/.eboks/digitalpost/E<lt>userE<gt>.json> (or in the directory
C<$ENV{EBOKS_DIGITALPOST}>). C<eboks-renew-digitalpost> keeps the logins
alive. Reading does not mark letters as read.

=cut
