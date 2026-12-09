package FediVid::InstanceKey;
use Mojo::Base -strict, -signatures;
use Crypt::OpenSSL::RSA;
use Fcntl qw(O_WRONLY O_CREAT O_TRUNC);
use File::Path qw(make_path);

# The instance actor's key pair. It signs only our own outgoing GET requests
# (fetching actors from servers that require signed fetches). It is created on
# first start. FEDIVID_INSTANCE_KEY_DIR (set per instance by script/instance)
# overrides the directory passed in, so instances never share a key.
sub load ($dir) {
    $dir = $ENV{FEDIVID_INSTANCE_KEY_DIR} if length($ENV{FEDIVID_INSTANCE_KEY_DIR} // '');
    make_path($dir, { mode => 0700 }) unless -d $dir;

    my $priv_file = "$dir/instance_private.pem";
    my $pub_file  = "$dir/instance_public.pem";

    unless (-f $priv_file && -f $pub_file) {
        my $rsa = Crypt::OpenSSL::RSA->generate_key(2048);
        _write($priv_file, $rsa->get_private_key_string,       0600);
        _write($pub_file,  $rsa->get_public_key_x509_string,   0644);
    }

    return (_read($priv_file), _read($pub_file));
}

sub _write ($file, $data, $mode) {
    sysopen(my $fh, $file, O_WRONLY | O_CREAT | O_TRUNC, $mode)
        or die "cannot write $file: $!\n";
    print {$fh} $data;
    close $fh or die "cannot close $file: $!\n";
    chmod $mode, $file;
}

sub _read ($file) {
    open my $fh, '<', $file or die "cannot read $file: $!\n";
    local $/;
    my $data = <$fh>;
    close $fh;
    return $data;
}

1;
