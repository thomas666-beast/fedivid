package FediVid::Password;
use Mojo::Base -strict, -signatures;
use Crypt::Eksblowfish::Bcrypt qw(bcrypt en_base64);

use Exporter 'import';
our @EXPORT_OK = qw(hash_password check_password dummy_check);

my $COST = 12;

# bcrypt works on bytes. Characters above U+00FF (emoji, CJK, ...) would make it
# die, so encode those as UTF-8. Passwords made only of characters up to U+00FF
# are left exactly as before, so existing hashes keep working.
sub _prep ($password) {
    $password = '' unless defined $password;
    utf8::encode($password) if $password =~ /[^\x00-\xFF]/;
    return $password;
}

sub hash_password ($password) {
    my $salt16  = _random_salt16();
    my $encoded = en_base64($salt16);
    my $setting = sprintf('$2a$%02d$%s', $COST, $encoded);
    return bcrypt(_prep($password), $setting);
}

sub check_password ($password, $hash) {
    return 0 unless defined $hash && length $hash;

    my $computed = eval { bcrypt(_prep($password), $hash) };
    return 0 unless defined $computed;

    return 0 unless length($computed) == length($hash);
    my $diff = 0;
    for my $i (0 .. length($hash) - 1) {
        $diff |= ord(substr($hash, $i, 1)) ^ ord(substr($computed, $i, 1));
    }
    return $diff == 0;
}

# Spend the same time as a real check, for usernames that don't exist.
my $DUMMY_HASH;
sub dummy_check ($password) {
    $DUMMY_HASH //= hash_password(unpack 'H*', _random_salt16());
    check_password($password, $DUMMY_HASH);
    return 0;
}

sub _random_salt16 {
    my $raw = '';
    open my $fh, '<:raw', '/dev/urandom' or die "open /dev/urandom: $!";
    my $got = read $fh, $raw, 16;
    close $fh;
    die "short read from /dev/urandom\n" unless defined $got && $got == 16;
    return $raw;
}

1;
