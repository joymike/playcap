#!/usr/bin/perl
use strict;
use warnings;
use Digest::SHA qw(sha256_hex);
use Encode qw(decode_utf8);
use Fcntl qw(:mode);
use FindBin qw($RealBin);
use File::Temp qw(tempfile);
use IPC::Open2;
use JSON::PP qw(encode_json decode_json);
use POSIX qw(strftime);

my $dir = $ENV{PLAYCAP_DIR} // '/Library/Application Support/PlayCap';
exit 0 if $> != 0 && !defined $ENV{PLAYCAP_DIR};
umask 0077;

sub open_keys {
    my ($path, $mode) = @_;
    open my $fh, '<', $path or return ();
    my @info = stat $fh;
    return () unless @info && S_ISREG($info[2]) &&
        ($info[2] & 07777) == ($mode // 0600) && $info[4] == $>;
    return $fh;
}

sub read_keys {
    my $fh = open_keys(@_) or return ();
    my %keys;
    while (my $line = <$fh>) {
        chomp $line;
        my ($key, $value) = split /=/, $line, 2;
        $keys{$key} = $value if defined $value;
    }
    return %keys;
}

sub write_lines {
    my ($file, $mode, @lines) = @_;
    my ($fh, $path) = tempfile('.remote-XXXXXXXX', DIR => $dir);
    my $ok = print {$fh} @lines;
    $ok = close($fh) && $ok;
    return 1 if $ok && chmod($mode, $path) && rename $path, "$dir/$file";
    unlink $path;
    return;
}

sub write_keys {
    my ($file, $mode, %keys) = @_;
    return write_lines($file, $mode, map { "$_=$keys{$_}\n" } sort keys %keys);
}

my %config = read_keys("$dir/remote.conf");
exit 0 unless ($config{url} // '') =~ m{\Ahttps://[a-z0-9-]+\.supabase\.co\z}
    && ($config{anon_key} // '') =~ /\A[A-Za-z0-9_.-]+\z/
    && ($config{device_secret} // '') =~ /\A[0-9a-f]{64}\z/;
my $pairing = sha256_hex("$config{url}\n$config{device_secret}\n");

sub rpc {
    my ($name, %body) = @_;
    $body{device_secret} = $config{device_secret};
    local $SIG{PIPE} = 'IGNORE';
    my $pid = open2(my $out, my $in, 'curl', '--disable', '--fail', '--silent',
        '--connect-timeout', '4', '--max-time', '8', '--max-filesize', '65536',
        '--header', "apikey: $config{anon_key}", '--header', 'Content-Type: application/json',
        '--data-binary', '@-', "$config{url}/rest/v1/rpc/$name");
    my $ok = print {$in} encode_json(\%body);
    $ok = close($in) && $ok;
    my $response = do { local $/; <$out> };
    close $out;
    waitpid $pid, 0;
    return $ok && $? == 0 ? ($response // '') : undef;
}

sub sync_command {
    my $response = rpc('device_fetch_commands');
    return unless defined $response;
    my $commands = eval { decode_json($response) };
    return unless ref($commands) eq 'ARRAY' && @$commands == 1 && ref($commands->[0]) eq 'HASH';
    my $command = $commands->[0];
    my $id = $command->{id} // '';
    return unless $id =~ /\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/;
    my %policy = read_keys("$dir/remote.policy", 0644);
    if (($policy{id} // '') ne $id) {
        my $today = strftime('%Y-%m-%d', localtime);
        my $day = $command->{local_day} // '';
        my $action = $command->{action} // '';
        my $minutes = $command->{minutes} // '';
        my $outcome = 'invalid';
        if ($day =~ /\A\d{4}-\d\d-\d\d\z/ &&
            (($action eq 'bonus_minutes' && $minutes =~ /\A(?:15|30|60)\z/) ||
             ($action =~ /\A(?:disable_limit_today|restore_limit|reset_today)\z/ && $minutes eq '0'))) {
            $outcome = $day eq $today ? 'applied' : 'expired';
        }
        if ($outcome eq 'applied') {
            if (($policy{date} // '') ne $today) {
                @policy{qw(date bonus limit_off)} = ($today, 0, 0);
            }
            if ($action eq 'reset_today') {
                @policy{qw(reset_day reset_pairing)} = ($today, $pairing);
                $outcome = 'pending';
            }
            elsif ($action eq 'bonus_minutes') { $policy{bonus} += $minutes * 60 }
            else { $policy{limit_off} = $action eq 'disable_limit_today' ? 1 : 0 }
        }
        @policy{qw(id outcome)} = ($id, $outcome);
        return unless write_keys('remote.policy', 0644, %policy);
    }
    if ($policy{outcome} eq 'pending') {
        return unless ($policy{reset_pairing} // '') eq $pairing;
        my %state = read_keys("$dir/state", 0644);
        if (($state{reset_id} // '') eq $id) {
            $policy{outcome} = 'applied';
        } elsif ($policy{reset_day} ne strftime('%Y-%m-%d', localtime)) {
            $policy{outcome} = 'expired';
        } else {
            return;
        }
        return unless write_keys('remote.policy', 0644, %policy);
    }
    rpc('device_ack_command', command_id => $id, outcome => $policy{outcome});
}

sub read_version_number {
    my ($path) = @_;
    open my $fh, '<', $path or return;
    my $value = <$fh> // '';
    chomp $value;
    return unless $value =~ /\A(?:0|[1-9][0-9]{0,11})\z/;
    return 0 + $value;
}

sub sync_update_status {
    my $version = read_version_number("$RealBin/VERSION");
    return unless defined $version;
    my $stamp = read_version_number("$dir/.update-checked");
    rpc('device_report_update_status', installed_version => $version,
        last_update_check_epoch => $stamp);
}

sub apply_default_limits {
    my $response = rpc('device_fetch_default_limits');
    return unless defined $response;
    my $request = eval { decode_json($response) };
    return unless ref($request) eq 'HASH';
    my $id = $request->{id} // '';
    return unless $id =~ /\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/;
    my @keys = qw(weekday_limit_min weekend_limit_min);
    for my $key (@keys) {
        my $value = $request->{$key} // '';
        return unless $value =~ /\A[0-9]{1,4}\z/ && $value <= 1440;
    }
    my $fh = open_keys("$dir/config", 0644) or return;
    my @lines = <$fh>;
    close $fh;
    my @updated = @lines;
    for my $key (@keys) {
        my $replacement = "$key=$request->{$key}\n";
        my $found;
        for my $line (@updated) {
            next unless index($line, "$key=") == 0;
            $line = $replacement;
            $found = 1;
        }
        unless ($found) {
            $updated[-1] .= "\n" if @updated && $updated[-1] !~ /\n\z/;
            push @updated, $replacement;
        }
    }
    return unless join('', @updated) eq join('', @lines) || write_lines('config', 0644, @updated);
    return $id;
}

sub sync_settings {
    my $request_id = apply_default_limits();
    my %local = read_keys("$dir/config", 0644);
    return unless %local;
    my %settings = (
        enabled => ($local{enabled} // '1') eq '1' ? JSON::PP::true : JSON::PP::false,
        allowed_start => $local{allowed_start} // '07:00',
        allowed_end => $local{allowed_end} // '21:00',
        targets => $local{targets} // 'roblox',
        target_user => $local{target_user} // '',
    );
    for my $key (qw(allowed_start allowed_end targets target_user)) {
        $settings{$key} = decode_utf8($settings{$key});
    }
    for my $key (qw(weekday_limit_min weekend_limit_min)) {
        my $minutes = $local{$key} // ($key eq 'weekday_limit_min' ? 120 : 180);
        $settings{$key} = $minutes =~ /\A[0-9]{1,15}\z/ ? 0 + $minutes : undef;
    }
    my $idle = $local{input_idle_sec} // '';
    $settings{input_idle_sec} = $idle =~ /\A[0-9]{1,9}\z/ && $idle >= 30 ? 0 + $idle : 120;
    my $reported = rpc('device_report_settings', %settings);
    if (defined $request_id && defined $reported) {
        rpc('device_ack_default_limits', request_id => $request_id);
    }
}

sub front_app {
    my ($value) = @_;
    if ($value =~ s/\A\$'(.*)'\z/$1/) {
        $value =~ s/\\(?:([0-7]{1,3})|x([0-9a-fA-F]{1,2})|(.))/
            defined $1 ? chr(oct($1)) : defined $2 ? chr(hex($2)) :
            $3 =~ m{['"\\]} ? $3 : ' '/gex;
    } else {
        $value =~ s/\\(.)/$1/gs;
    }
    $value = decode_utf8($value);
    $value =~ s/[[:cntrl:]]/ /g;
    return substr($value, 0, 255);
}

sub parse_tick {
    my ($line, $source_id) = @_;
    return unless $line =~ /\A((\d{4}-\d\d-\d\d)T\d\d:\d\d:\d\d)([+-])(\d\d)(\d\d)
        \ pairing=\Q$pairing\E
        \ used_sec=(\d+)\ limit_sec=(\d+)\ limit_off=([01])\ status=([a-z-]+)\ idle_sec=(\d+|unknown)
        \ event=tick\ matched=.*?\ front_app=(.*?)\ last_input=\S+
        \ charged_sec=(\d+)\ rule=([a-z-]+)\ ended=(none|daily-limit|curfew)\n\z/x;
    return {
        source_id => $source_id, sampled_at => "$1$3$4:$5", local_day => $2,
        utc_offset_min => ($3 eq '-' ? -1 : 1) * ($4 * 60 + $5),
        used_sec => 0+$6, limit_sec => 0+$7, limit_off => $8 eq '1' ? JSON::PP::true : JSON::PP::false,
        status => $9, idle_sec => $10 eq 'unknown' ? undef : 0+$10,
        front_app => front_app($11), charged_sec => 0+$12, rule => $13, ended => $14,
    };
}

sub sync_ticks {
    my %cursor = read_keys("$dir/remote.cursor");
    %cursor = () unless ($cursor{pairing} // '') eq $pairing;
    my @logs;
    for my $name ('play.log', 'play.log.1') {
        open my $fh, '<', "$dir/$name" or next;
        my $inode = (stat $fh)[1];
        open my $stat, '-|', '/usr/bin/stat', '-f', '%i-%B', "$dir/$name" or next;
        my $identity = <$stat> // '';
        close $stat;
        chomp $identity;
        next unless $identity =~ /\A$inode-\d+\z/;
        next if @logs && $logs[0][0] eq $identity;
        unshift @logs, [$identity, $fh];
    }
    while (@logs > 1 && $logs[0][0] ne ($cursor{file} // '') && $logs[1][0] eq ($cursor{file} // '')) {
        shift @logs;
    }
    for my $log (@logs) {
        my ($identity, $fh) = @$log;
        my $offset = $identity eq ($cursor{file} // '') ? ($cursor{offset} // 0) : 0;
        seek $fh, $offset, 0 or return;
        my @rows;
        while (my $line = <$fh>) {
            last unless $line =~ /\n\z/;
            my $row = parse_tick($line, "$identity-$offset");
            push @rows, $row if $row;
            $offset = tell $fh;
            last if @rows == 250;
        }
        return if @rows && !defined rpc('device_push_ticks', rows => \@rows);
        return unless write_keys('remote.cursor', 0600, pairing => $pairing, file => $identity, offset => $offset);
        return if @rows == 250;
    }
}

sync_command();
sync_ticks();
sync_update_status();
sync_settings();
