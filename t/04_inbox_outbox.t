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
use Mojo::JSON qw(decode_json encode_json);
use Mojo::Transaction::HTTP;


# --- Fake UA: captures outbound, never hits the network ---
package FakeUA {
    use Mojo::Base -strict, -signatures;


    sub new ($class) { bless {}, $class }


    sub build_tx ($self, $method, $url, @rest) {
        my $tx = Mojo::Transaction::HTTP->new;
        $tx->req->method($method);
        $tx->req->url->parse($url);
        return $tx;
    }


    sub start ($self, $tx) {
        $tx->res->code(202);
        $tx->res->headers->content_type('application/activity+json');
        $tx->res->body('{"status":"ok"}');
        return $tx;
    }
}


package main;


local $ENV{FEDIVID_RATE_LIMIT_DISABLED} = 1;


local $ENV{FEDIVID_ADMIN_SECRET} = 'test-admin-token';


my $t  = Test::Mojo->new('FediVid');
my $pg = setup_test_db($t->app);


# Create alice via the API so she gets a real RSA key pair
$t->post_ok('/api/users',
    { 'X-Admin-Token' => 'test-admin-token' },
    json => { username => 'alice' },
)->status_is(201);


# --- Unknown user ---
$t->get_ok('/users/nobody/outbox')->status_is(404);
$t->post_ok('/users/nobody/inbox', json => { type => 'Follow' })
  ->status_is(404);


# --- Empty outbox for real user ---
$t->get_ok('/users/alice/outbox')
  ->status_is(200)
  ->content_type_like(qr{^application/activity\+json})
  ->json_is('/type',         'OrderedCollection')
  ->json_is('/totalItems',   0)
  ->json_is('/orderedItems', [])
  ->json_is('/id', 'http://localhost:3000/users/alice/outbox');


# --- Unsigned POST -> 401 ---
$t->post_ok('/users/alice/inbox', json => { type => 'Follow' })
  ->status_is(401)
  ->json_is('/error', 'missing_signature');


# --- Set up remote actor ---
my $remote_rsa  = Crypt::OpenSSL::RSA->generate_key(2048);
my $remote_priv = $remote_rsa->get_private_key_string();
my $remote_pub  = $remote_rsa->get_public_key_x509_string();
my $remote_key_id = 'https://remote.test/users/bob#main-key';
my $actor_url     = 'https://remote.test/users/bob';


$pg->db->query(
    'INSERT INTO remote_actors (url, actor, public_key, fetched_at)
          VALUES (?, ?, ?, NOW())',
    $actor_url,
    encode_json({
        id    => $actor_url,
        type  => 'Person',
        inbox => 'https://remote.test/users/bob/inbox',
        publicKey => {
            id           => $remote_key_id,
            owner        => $actor_url,
            publicKeyPem => $remote_pub,
        },
    }),
    $remote_pub,
);


# Replace the app's UA so outbound delivery is captured, not sent
$t->app->ua(FakeUA->new);


# --- Signed Follow -> 202 ---
my $body = encode_json({
    '@context' => 'https://www.w3.org/ns/activitystreams',
    type       => 'Follow',
    actor      => $actor_url,
    object     => 'http://localhost:3000/users/alice',
});

# Absolute URL: the signature covers the Host header, so the request must
# already know its host when it is signed.
my $inbox_url = $t->ua->server->url->clone->path('/users/alice/inbox');
my $tx = $t->ua->build_tx(POST => $inbox_url);
$tx->req->headers->content_type('application/activity+json');
$tx->req->body($body);
sign_request($tx->req, $remote_key_id, $remote_priv);
$t->ua->start($tx);
is($tx->res->code, 202, 'signed Follow accepted')
    or diag $tx->res->body;


# --- The follower is recorded as accepted ---
my $follower = $pg->db->query(
    'SELECT remote_actor, remote_inbox, accepted
       FROM followers WHERE local_user = ?', 'alice'
)->hash;
ok $follower, 'follower row created';
is $follower->{remote_actor}, $actor_url, 'follower is bob';
is $follower->{remote_inbox}, 'https://remote.test/users/bob/inbox', 'follower inbox stored';
ok $follower->{accepted}, 'follower marked accepted';


# --- The Accept is queued for the delivery worker ---
my $deliveries = $pg->db->query(
    'SELECT inbox_url, activity, attempts, completed_at
       FROM deliveries WHERE username = ? ORDER BY id', 'alice'
)->hashes;
is scalar(@$deliveries), 1, 'one delivery queued';

my $d   = $deliveries->[0];
my $act = decode_json($d->{activity});
is $d->{inbox_url}, 'https://remote.test/users/bob/inbox', 'delivery goes to bob\'s inbox';
is $d->{attempts}, 0, 'delivery not attempted yet';
ok !defined $d->{completed_at}, 'delivery not completed yet';
is $act->{type},          'Accept', 'queued activity is an Accept';
is $act->{actor},         'http://localhost:3000/users/alice', 'Accept is from alice';
is $act->{object}{type},  'Follow', 'Accept wraps the Follow';
is $act->{object}{actor}, $actor_url, 'Follow was from bob';


# --- Accepts are not public: the outbox stays empty ---
$t->get_ok('/users/alice/outbox')
  ->status_is(200)
  ->json_is('/totalItems', 0);


done_testing();
