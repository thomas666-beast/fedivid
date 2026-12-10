package TestDB;
use Mojo::Base -strict, -signatures;
use Exporter 'import';
our @EXPORT_OK = qw(setup_test_db);

BEGIN {
    # Test defaults: the app is configured from the environment only.
    $ENV{MOJO_MODE}                //= 'development';
    $ENV{FEDIVID_ADMIN_SECRET}     //= 'test-admin-token';
    $ENV{FEDIVID_SESSION_SECRET}   //= 'test-session-secret';
    $ENV{FEDIVID_SCHEME}           //= 'http';
    $ENV{FEDIVID_DOMAIN}           //= 'localhost:3000';
    $ENV{FEDIVID_BASE_URL}         //= 'http://localhost:3000';
    $ENV{FEDIVID_ALLOW_SIGNUP}     //= 1;
    $ENV{FEDIVID_KNOWN_INSTANCES}  //= 'localhost:3001,localhost:3002';
}

sub setup_test_db ($app) {
    my $pg = $app->pg;
    $pg->db->query('DROP TABLE IF EXISTS worker_heartbeats CASCADE');
    $pg->db->query('DROP TABLE IF EXISTS announces CASCADE');
    $pg->db->query('DROP TABLE IF EXISTS messages CASCADE');
    $pg->db->query('DROP TABLE IF EXISTS comments CASCADE');
    $pg->db->query('DROP TABLE IF EXISTS rate_limits CASCADE');
    $pg->db->query('DROP TABLE IF EXISTS notifications CASCADE');
    $pg->db->query('DROP TABLE IF EXISTS remote_videos CASCADE');
    $pg->db->query('DROP TABLE IF EXISTS deliveries CASCADE');
    $pg->db->query('DROP TABLE IF EXISTS following CASCADE');
    $pg->db->query('DROP TABLE IF EXISTS likes CASCADE');
    $pg->db->query('DROP TABLE IF EXISTS outbox_activities CASCADE');
    $pg->db->query('DROP TABLE IF EXISTS videos CASCADE');
    $pg->db->query('DROP TABLE IF EXISTS followers CASCADE');
    $pg->db->query('DROP TABLE IF EXISTS remote_actors CASCADE');
    $pg->db->query('DROP TABLE IF EXISTS activities CASCADE');
    $pg->db->query('DROP TABLE IF EXISTS users CASCADE');
    $pg->db->query('DROP TABLE IF EXISTS mojo_migrations CASCADE');
    $pg->migrations
       ->from_file($app->home->rel_file('migrations.sql'))
       ->migrate;
    return $pg;
}

1;
