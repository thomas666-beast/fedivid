package FediVid::VideoProbe;
use Mojo::Base -strict, -signatures;
use Mojo::JSON qw(decode_json);
use FediVid::Proc qw(run_cmd);

use Exporter 'import';
our @EXPORT_OK = qw(probe_video);

# Containers we accept. Anything else (HLS playlists, concat lists, SDP, image
# sequences, ...) can make ffmpeg read other files or URLs, so it is refused.
my %ALLOWED_FORMATS = map { $_ => 1 } qw(
    mov mp4 m4a 3gp 3g2 mj2 matroska webm avi flv ogg
);

use constant MAX_SIDE => 7680;

sub probe_video ($path) {
    return (undef, 'file does not exist') unless -f $path;

    my @cmd = (
        'ffprobe',
        '-v', 'error',
        '-protocol_whitelist', 'file',
        '-print_format', 'json',
        '-show_format',
        '-show_streams',
        $path,
    );

    my ($exit, $out) = run_cmd(30, @cmd);
    return (undef, "ffprobe exit $exit: $out") if $exit != 0;

    my $data = eval { decode_json($out) };
    return (undef, 'ffprobe returned invalid JSON') unless $data;

    my $format_name = $data->{format}{format_name} // '';
    my @tokens = split /,/, $format_name;
    return (undef, "unsupported container '$format_name'")
        unless @tokens && !grep { !$ALLOWED_FORMATS{$_} } @tokens;

    my $streams = $data->{streams} // [];
    my ($video) = grep { ($_->{codec_type} // '') eq 'video' } @$streams;
    return (undef, 'no video stream found') unless $video;

    my $duration = $data->{format}{duration} // $video->{duration};
    return (undef, 'no duration reported')
        unless defined $duration && $duration =~ /\A[0-9]+(?:\.[0-9]+)?\z/;

    my $max_seconds = $ENV{FEDIVID_MAX_VIDEO_SECONDS} // 14_400;
    return (undef, 'video is too long') if $duration > $max_seconds;

    my $width  = $video->{width}  // 0;
    my $height = $video->{height} // 0;
    return (undef, 'no dimensions reported') unless $width && $height;
    return (undef, 'video dimensions are too large')
        if $width > MAX_SIDE || $height > MAX_SIDE;

    return ({
        duration_seconds => 0 + $duration,
        width            => 0 + $width,
        height           => 0 + $height,
        codec            => $video->{codec_name} // 'unknown',
        format           => $format_name,
    }, undef);
}

1;
