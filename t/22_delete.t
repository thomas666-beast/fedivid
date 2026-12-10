use Mojo::Base -strict, -signatures;
use Test::More;
use Test::Mojo;
use FindBin;
use lib "$FindBin::Bin/../lib";
use lib "$FindBin::Bin/lib";
use TestDB qw(setup_test_db);
use FediVid;
use FediVid::Signature qw(sign_request);
use Crypt::OpenSSL::RSA;
use Mojo::JSON qw(encode_json);
use Mojo::Transaction::HTTP;


local $ENV{FEDIVID_RATE_LIMIT_DISABLED} = 1;


my $t  = Test::Mojo->new('FediVid');
my $pg = setup_test_db($t->app);


$t->post_ok('/api/users',
    { 'X-Admin-Token' => 'test-admin-token' },
    json => { username => 'alice' }, )
  ->status_is(201);


my $remote_rsa  = Crypt::OpenSSL::RSA->generate_key(2048);
my $remote_priv = $remote_rsa->get_private_key_string();
my $remote_pub  = $remote_rsa->get_public_key_x509_string();
my $key_id      = 'https://remote.test/users/bob#main-key';
my $actor_url   = 'https://remote.test/users/bob';


$pg->db->query(
    'INSERT INTO remote_actors (url, actor, public_key, fetched_at)
          VALUES (?, ?, ?, NOW())',
    $actor_url,
    encode_json({
        id    => $actor_url,
        type  => 'Person',
        inbox => 'https://remote.test/users/bob/inbox',
        publicKey => {
            id           => $key_id,
            owner        => $actor_url,
            publicKeyPem => $remote_pub,
        },
    }),
    $remote_pub,
);


# Fake UA so Accept delivery doesn't hit the network
{
    package FakeUA;
    use Mojo::Base -strict, -signatures;
    sub new ($class) { bless {}, $class }
    sub build_tx ($self, $method, $url, @rest) {
        my $tx = Mojo::Transaction::HTTP->new;
        $tx->req->method($method);
        $tx->req->url->parse($url);
        my $headers = shift @rest if ref $rest[0] eq 'HASH';
        $tx->req->headers->from_hash($headers) if $headers;
        return $tx;
    }
    sub start ($self, $tx) {
        $tx->res->code(202);
        $tx->res->headers->content_type('application/activity+json');
        $tx->res->body('{"status":"ok"}');
        return $tx;
    }
}


$t->app->ua(FakeUA->new);


# Sign against the test server's absolute URL so the signed Host header is the
# one that is actually sent.
sub signed_post ($path, $payload) {
    my $url = $t->ua->server->url->clone->path($path);
    my $tx  = $t->ua->build_tx(POST => $url);
    $tx->req->headers->content_type('application/activity+json');
    $tx->req->body(encode_json($payload));
    sign_request($tx->req, $key_id, $remote_priv);
    $t->ua->start($tx);
    return $tx;
}


# --- Setup: Follow creates a follower row ---
{
    my $tx = signed_post('/users/alice/inbox', {
        type   => 'Follow',
        actor  => $actor_url,
        object => 'http://localhost:3000/users/alice',
    });
    is $tx->res->code, 202, 'Follow accepted'
        or diag 'response: ' . ($tx->res->body // '');


    my $row = $pg->db->query(
        'SELECT 1 FROM followers WHERE local_user = ? AND remote_actor = ?',
        'alice', $actor_url
    )->array;
    ok $row, 'follower row created';
}


# --- Delete self removes the follower row ---
{
    my $tx = signed_post('/users/alice/inbox', {
        type   => 'Delete',
        actor  => $actor_url,
        object => $actor_url,
    });
    is $tx->res->code, 202, 'Delete accepted'
        or diag 'response: ' . ($tx->res->body // '');


    my $row = $pg->db->query(
        'SELECT 1 FROM followers WHERE local_user = ? AND remote_actor = ?',
        'alice', $actor_url
    )->array;
    ok !$row, 'follower row removed';
}


# --- Delete of a non-self object is ignored (no cascade) ---
{
    # Re-follow first
    signed_post('/users/alice/inbox', {
        type   => 'Follow',
        actor  => $actor_url,
        object => 'http://localhost:3000/users/alice',
    });


    # Delete pointing at some post, not the actor
    my $tx = signed_post('/users/alice/inbox', {
        type   => 'Delete',
        actor  => $actor_url,
        object => 'https://remote.test/posts/123',
    });
    is $tx->res->code, 202, 'non-self Delete accepted'
        or diag 'response: ' . ($tx->res->body // '');


    my $row = $pg->db->query(
        'SELECT 1 FROM followers WHERE local_user = ? AND remote_actor = ?',
        'alice', $actor_url
    )->array;
    ok $row, 'follower row NOT removed';
}


done_testing();
