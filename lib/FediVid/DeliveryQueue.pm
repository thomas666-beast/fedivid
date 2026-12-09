package FediVid::DeliveryQueue;
use Mojo::Base -strict, -signatures;
use Mojo::JSON qw(encode_json);

use Exporter 'import';
our @EXPORT_OK = qw(enqueue);

use constant PUBLIC_IDS => (
    'https://www.w3.org/ns/activitystreams#Public',
    'as:Public',
    'Public',
);

sub enqueue ($db, $username, $inbox_url, $activity) {
    return (0, 'no inbox url') unless $inbox_url;
    return (0, 'invalid inbox url')
        unless !ref $inbox_url && $inbox_url =~ m{\Ahttps?://\S+\z}i;
    return (0, 'activity has no id') unless $activity->{id};

    my $json = encode_json($activity);

    $db->query(
        'INSERT INTO deliveries (username, inbox_url, activity, activity_id)
              VALUES (?, ?, ?, ?)',
        $username, $inbox_url, $json, $activity->{id}
    );

    # Only public activities are listed in the outbox. Direct messages,
    # follows and accepts are delivered but never published there.
    if (_is_public($activity)) {
        $db->query(
            'INSERT INTO outbox_activities (username, activity, activity_id)
                  VALUES (?, ?, ?)
             ON CONFLICT (activity_id) DO NOTHING',
            $username, $json, $activity->{id}
        );
    }

    return (1, undef);
}

sub _is_public ($act) {
    my $obj = ref $act->{object} eq 'HASH' ? $act->{object} : {};
    my %public = map { $_ => 1 } PUBLIC_IDS;

    for my $field ($act->{to}, $act->{cc}, $obj->{to}, $obj->{cc}) {
        next unless defined $field;
        for my $v (ref $field eq 'ARRAY' ? @$field : ($field)) {
            return 1 if defined $v && !ref $v && $public{$v};
        }
    }
    return 0;
}

1;
