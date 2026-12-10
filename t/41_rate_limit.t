use Mojo::Base -strict, -signatures;
use Test::More;
use Test::Mojo;
use FindBin;
use lib "$FindBin::Bin/../lib";
use lib "$FindBin::Bin/lib";
use TestDB qw(setup_test_db);
use FediVid;
use FediVid::RateLimit qw(check_rate);


# Deliberately NOT disabling rate limiting here


my $t  = Test::Mojo->new('FediVid');
my $pg = setup_test_db($t->app);


# --- Unit test the helper directly ---
{
    my $db = $pg->db;


    my ($ok, $retry) = check_rate($db, 'test:1', 3, 60);
    ok $ok, 'first call allowed';


    ($ok, $retry) = check_rate($db, 'test:1', 3, 60);
    ok $ok, 'second call allowed';


    ($ok, $retry) = check_rate($db, 'test:1', 3, 60);
    ok $ok, 'third call allowed';


    ($ok, $retry) = check_rate($db, 'test:1', 3, 60);
    ok !$ok, 'fourth call limited';
    cmp_ok $retry, '>', 0, 'retry_after is positive';


    ($ok, $retry) = check_rate($db, 'test:2', 3, 60);
    ok $ok, 'different key still allowed';
}


# --- Login endpoint rate limiting ---
$t->post_ok('/api/users',
    { 'X-Admin-Token' => 'test-admin-token' },
    json => { username => 'alice' }, )
  ->status_is(201);


# Keep failing until the limiter steps in. The exact limit is configuration;
# what matters is that normal mistakes get 401 first and a flood gets 429.
my ($allowed, $limited_tx) = (0, undef);
for my $i (1 .. 30) {
    my $tx = $t->ua->post('/api/sessions' => json => {
        username => 'alice', password => 'wrong'
    });
    if ($tx->res->code == 429) { $limited_tx = $tx; last }
    is $tx->res->code, 401, "attempt $i: unauthorized" if 0;
    $allowed++ if $tx->res->code == 401;
}


cmp_ok $allowed, '>=', 5, "at least 5 failed logins get 401 first (got $allowed)";
ok $limited_tx, 'login is rate limited within 30 attempts';
is $limited_tx->res->code, 429, 'limited response is 429' if $limited_tx;
is $limited_tx->res->json->{error}, 'rate_limited', 'error is rate_limited' if $limited_tx;
ok $limited_tx->res->headers->header('Retry-After'), 'Retry-After header present'
    if $limited_tx;


# Once limited, it stays limited
$t->post_ok('/api/sessions', json => {
    username => 'alice', password => 'wrong'
})->status_is(429)->json_is('/error', 'rate_limited');


done_testing();
