use Mojo::Base -strict;
use Test::More;
use Test::Mojo;
use FindBin;
use lib "$FindBin::Bin/../lib";
use FediVid;
use lib "$FindBin::Bin/lib";
use TestDB qw(setup_test_db);


my $t  = Test::Mojo->new('FediVid');
my $pg = setup_test_db($t->app);


$pg->db->query('INSERT INTO users (username) VALUES (?)', 'alice');


# Known user
$t->get_ok('/.well-known/webfinger?resource=acct:alice@localhost:3000')
  ->status_is(200)
  ->content_type_like(qr{^application/jrd\+json})
  ->json_is('/subject',      'acct:alice@localhost:3000')
  ->json_is('/links/0/rel',  'self')
  ->json_is('/links/0/type', 'application/activity+json')
  ->json_is('/links/0/href', 'http://localhost:3000/users/alice');


# Names match case-insensitively; the answer uses the stored spelling
$t->get_ok('/.well-known/webfinger?resource=acct:ALICE@localhost:3000')
  ->status_is(200)
  ->json_is('/subject',      'acct:alice@localhost:3000')
  ->json_is('/links/0/href', 'http://localhost:3000/users/alice');


# The actor URL works as the resource too
$t->get_ok('/.well-known/webfinger?resource=http://localhost:3000/users/alice')
  ->status_is(200)
  ->json_is('/links/0/href', 'http://localhost:3000/users/alice');


# The instance actor (acct:DOMAIN@DOMAIN) points to /actor
$t->get_ok('/.well-known/webfinger?resource=acct:localhost:3000@localhost:3000')
  ->status_is(200)
  ->json_is('/subject',      'acct:localhost:3000@localhost:3000')
  ->json_is('/links/0/href', 'http://localhost:3000/actor');


# Valid format, user does not exist
$t->get_ok('/.well-known/webfinger?resource=acct:bob@localhost:3000')
  ->status_is(404);


# Wrong domain
$t->get_ok('/.well-known/webfinger?resource=acct:alice@elsewhere.test')
  ->status_is(404);


# Missing param: 400 Bad Request (RFC 7033)
$t->get_ok('/.well-known/webfinger')
  ->status_is(400);


# A disabled user is not discoverable
$pg->db->query('UPDATE users SET disabled_at = NOW() WHERE username = ?', 'alice');
$t->get_ok('/.well-known/webfinger?resource=acct:alice@localhost:3000')
  ->status_is(404);


done_testing();
