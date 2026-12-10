use Mojo::Base -strict, -signatures;
use Test::More;
use Test::Mojo;
use FindBin;
use lib "$FindBin::Bin/../lib";
use lib "$FindBin::Bin/lib";
use TestDB qw(setup_test_db);
use FediVid;
use FediVid::Password qw(hash_password check_password);
use Mojo::Util qw(b64_encode);


local $ENV{FEDIVID_RATE_LIMIT_DISABLED} = 1;


my $t  = Test::Mojo->new('FediVid');
my $pg = setup_test_db($t->app);


$t->post_ok('/api/users',
    { 'X-Admin-Token' => 'test-admin-token' },
    json => { username => 'alice' }, )
  ->status_is(201);


# --- Password hashing primitives ---
{
    my $hash = hash_password('correct horse battery staple');
    ok $hash, 'hash produced';
    like $hash, qr/^\$2a\$/, 'looks like bcrypt ($2a$)';
    ok check_password('correct horse battery staple', $hash), 'correct password verifies';
    ok !check_password('wrong', $hash), 'wrong password rejected';
    ok !check_password('correct horse battery staple', undef), 'undef hash rejects';
}


# The first password is set directly: changing it through the API needs a session.
$pg->db->query(
    'UPDATE users SET password_hash = ? WHERE username = ?',
    hash_password('hunter2hunter2'), 'alice'
);


# --- Changing a password without a session is refused ---
$t->post_ok('/api/users/alice/password', json => {
    current_password => 'hunter2hunter2',
    new_password     => 'brand-new-password',
})->status_is(401)->json_is('/error', 'unauthorized');


# --- Login with wrong password ---
$t->post_ok('/api/sessions', json => {
    username => 'alice', password => 'wrong'
})->status_is(401)->json_is('/error', 'invalid_credentials');


# --- Login with unknown user ---
$t->post_ok('/api/sessions', json => {
    username => 'nobody', password => 'whatever'
})->status_is(401);


# --- Login with correct password ---
$t->post_ok('/api/sessions', json => {
    username => 'alice', password => 'hunter2hunter2'
})->status_is(200)->json_is('/username', 'alice');


my $cookie = $t->tx->res->cookie('fedivid_session');
ok $cookie, 'session cookie set';


# --- me endpoint with cookie ---
$t->get_ok('/api/sessions/me')
  ->status_is(200)
  ->json_is('/username', 'alice');


# --- Change password through the session ---
$t->post_ok('/api/users/alice/password', json => {
    current_password => 'wrong',
    new_password     => 'brand-new-password',
})->status_is(403)->json_is('/error', 'wrong_password');


$t->post_ok('/api/users/alice/password', json => {
    new_password => 'brand-new-password',
})->status_is(400)->json_is('/error', 'missing_fields');


$t->post_ok('/api/users/alice/password', json => {
    current_password => 'hunter2hunter2',
    new_password     => 'short',
})->status_is(400)->json_is('/error', 'weak_password');


$t->post_ok('/api/users/alice/password', json => {
    current_password => 'hunter2hunter2',
    new_password     => 'brand-new-password',
})->status_is(200)->json_is('/ok', 1);


# The session that made the change stays signed in
$t->get_ok('/api/sessions/me')->status_is(200)->json_is('/username', 'alice');


# Old password no longer works, new one does
$t->ua->cookie_jar->empty;
$t->post_ok('/api/sessions', json => {
    username => 'alice', password => 'hunter2hunter2'
})->status_is(401);


# --- Tampered cookie rejected ---
{
    my $bad = b64_encode('alice:9999999999.badsig', '');
    $t->ua->cookie_jar->empty;
    $t->get_ok('/api/sessions/me', { Cookie => "fedivid_session=$bad" })
      ->status_is(401);
}


# --- Log in with the new password ---
$t->ua->cookie_jar->empty;
$t->post_ok('/api/sessions', json => {
    username => 'alice', password => 'brand-new-password'
})->status_is(200);


# --- Session cookie can drive upload (no signature needed) ---
my $sample = '/tmp/fedivid-session-test.mp4';
system('ffmpeg', '-y', '-loglevel', 'error',
    '-f', 'lavfi', '-i', 'testsrc=duration=1:size=160x120:rate=10',
    '-pix_fmt', 'yuv420p',
    $sample,
) == 0 or die "ffmpeg failed";
my $bytes = do {
    open my $fh, '<:raw', $sample or die $!;
    local $/; <$fh>;
};


$t->post_ok('/users/alice/videos', json => {
    title        => 'Session upload',
    content_type => 'video/mp4',
    data         => b64_encode($bytes, ''),
})->status_is(201);


# --- Logout clears cookie ---
$t->delete_ok('/api/sessions')->status_is(200);


$t->get_ok('/api/sessions/me')->status_is(401);


done_testing();
