package FediVid::Signature;
use Mojo::Base -strict, -signatures;
use Crypt::OpenSSL::RSA;
use Mojo::Date;
use Mojo::Util qw(b64_encode);
use Digest::SHA qw(sha256);
use MIME::Base64 qw(decode_base64);

use Exporter 'import';
our @EXPORT_OK = qw(sign_request verify_request verify_digest signature_key_id);

my $MAX_SKEW = 900;   # seconds; 15 minutes, tolerant of clocks without NTP

sub _target ($req) {
    my $target = $req->url->path->to_string;
    my $query  = $req->url->query->to_string;
    $target .= "?$query" if length $query;
    return $target;
}

# HTTP-signs a request. Adds Date, Host, Digest (only when there is a body) and
# the signature itself. The signature goes in the Signature header (what
# Mastodon and most servers read) and, for older code paths, Authorization.
sub sign_request ($req, $key_id, $private_pem) {
    my $rsa = Crypt::OpenSSL::RSA->new_private_key($private_pem);
    $rsa->use_sha256_hash;

    my $date = Mojo::Date->new(time)->to_string;
    $req->headers->header(Date => $date);

    # Fall back to the bare hostname so we always send a valid Host header.
    my $host = $req->url->host_port;
    $host = $req->url->host unless defined $host;
    $host = $req->headers->header('Host') unless defined $host;
    $req->headers->header(Host => $host) if defined $host;

    my $method = $req->method;
    my $target = _target($req);

    my $body = $req->body;
    my $digest_header;
    if (defined $body && length $body) {
        $digest_header = 'SHA-256=' . b64_encode(sha256($body), '');
        $req->headers->header(Digest => $digest_header);
    }

    my @to_sign = ('(request-target)', 'host', 'date');
    push @to_sign, 'digest' if defined $digest_header;

    my @lines;
    for my $h (@to_sign) {
        if ($h eq '(request-target)') {
            push @lines, '(request-target): ' . lc($method) . " $target";
        } else {
            push @lines, "$h: " . ($req->headers->header(ucfirst $h) // '');
        }
    }

    my $signature = b64_encode($rsa->sign(join("\n", @lines)), '');

    my $value = sprintf 'keyId="%s",algorithm="rsa-sha256",headers="%s",signature="%s"',
        $key_id, join(' ', @to_sign), $signature;

    $req->headers->header(Signature     => $value);
    $req->headers->header(Authorization => "Signature $value");
    return $req;
}

# Reads the signature parameters from the Signature header, or from an
# Authorization: Signature header. Returns (\%params, undef) or (undef, $error).
sub _params ($req) {
    my $raw = $req->headers->header('Signature');

    unless (defined $raw && length $raw) {
        my $auth = $req->headers->header('Authorization');
        return (undef, 'missing Signature or Authorization header')
            unless defined $auth && length $auth;
        return (undef, 'Authorization is not a Signature header')
            unless $auth =~ s/\A\s*Signature\s+//i;
        $raw = $auth;
    }

    my %p;
    while ($raw =~ /(\w+)="([^"]*)"/g) { $p{$1} = $2 }
    return (\%p, undef);
}

# The keyId named in the request's signature, or undef.
sub signature_key_id ($req) {
    my ($p) = _params($req);
    return $p ? $p->{keyId} : undef;
}

sub verify_request ($req, $public_pem) {
    my ($p, $perr) = _params($req);
    return (0, $perr) unless $p;

    for my $need (qw(keyId headers signature)) {
        return (0, "missing $need in signature") unless exists $p->{$need};
    }
    my $alg = lc($p->{algorithm} // 'hs2019');
    return (0, 'unsupported algorithm') unless $alg eq 'rsa-sha256' || $alg eq 'hs2019';

    my @headers = split ' ', lc $p->{headers};

    # Do not accept signatures that skip the parts that bind them to this request.
    return (0, '(request-target) must be signed')
        unless grep { $_ eq '(request-target)' } @headers;
    return (0, 'date must be signed')
        unless grep { $_ eq 'date' } @headers;

    my $body = $req->body;
    return (0, 'digest must be signed when the request has a body')
        if defined $body && length $body && !grep { $_ eq 'digest' } @headers;

    my @lines;
    for my $h (@headers) {
        if ($h eq '(request-target)') {
            push @lines, '(request-target): ' . lc($req->method) . ' ' . _target($req);
        } else {
            my $val = $req->headers->header(ucfirst $h);
            $val = $req->url->host_port if !defined $val && $h eq 'host';
            return (0, "signed header $h is missing from request") unless defined $val;
            push @lines, "$h: $val";
        }
    }

    my $sig = eval { decode_base64($p->{signature}) };
    return (0, 'signature is not valid base64') unless defined $sig && length $sig;

    my $rsa = eval { Crypt::OpenSSL::RSA->new_public_key($public_pem) };
    return (0, 'invalid public key') unless $rsa;
    $rsa->use_sha256_hash;

    my $ok = eval { $rsa->verify(join("\n", @lines), $sig) };
    return (0, 'signature does not verify') unless $ok;

    my $date_hdr = $req->headers->header('Date');
    return (0, 'missing Date header') unless defined $date_hdr && length $date_hdr;
    my $signed_at = eval { Mojo::Date->new($date_hdr)->epoch };
    return (0, 'unparseable Date header') unless defined $signed_at;
    my $skew = abs(time - $signed_at);
    return (0, "Date skew ${skew}s exceeds ${MAX_SKEW}s") if $skew > $MAX_SKEW;

    return (1, undef);
}

# The Digest header must match the body (only SHA-256 is supported, matching
# what sign_request emits).
sub verify_digest ($req) {
    my $body = $req->body;
    return (1, undef) unless defined $body && length $body;

    my $hdr = $req->headers->header('Digest');
    return (0, 'request has a body but no Digest header') unless $hdr;
    return (0, 'unsupported Digest algorithm (only SHA-256)')
        unless $hdr =~ /\ASHA-256=(.+)\z/i;

    my $claimed  = $1;
    my $computed = b64_encode(sha256($body), '');
    return (0, 'Digest does not match body') unless $computed eq $claimed;
    return (1, undef);
}

1;
