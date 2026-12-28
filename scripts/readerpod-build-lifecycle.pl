#!/usr/bin/perl
use strict;
use warnings;
use Fcntl qw(:DEFAULT :flock :mode);
use File::Path qw(make_path);
use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use Digest::SHA qw(sha256_hex);
use JSON::PP qw(decode_json);
use Text::ParseWords qw(shellwords);
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC sleep);
use POSIX qw(WNOHANG setpgid);
use IO::Select;
use Errno qw(EAGAIN EWOULDBLOCK EINTR ESRCH);
our $process_scan_deadline;
our ($cleanup_interrupted, $cleanup_deadline);
sub can_reclaim {
    return !$cleanup_interrupted &&
        (!defined($cleanup_deadline) || clock_gettime(CLOCK_MONOTONIC) < $cleanup_deadline);
}

die "Managed Xcode build refuses an inherited XCODE_XCCONFIG_FILE\n" if length($ENV{XCODE_XCCONFIG_FILE} // "");
my ($root, $cache, $result, @command) = @ARGV;
my $maintenance = @command == 1 && $command[0] eq '--reap-completed' && !length($result);
die "Expected managed Xcode command\n" unless (abs_path($root) // "") eq $root &&
    ($maintenance || (@command >= 5 && $command[0] eq '/usr/bin/xcodebuild' &&
    $command[1] eq '-project' && $command[2] eq "$root/ios/ReaderPod.xcodeproj" &&
    $command[3] eq '-derivedDataPath' && $command[4] eq "$root/DerivedData"));
my $derived = "$root/DerivedData";
my $scratch = "$derived/.readerpod-scratch-v1";
my $account_home = abs_path((getpwuid($>))[7] // "") // "";
die "Unexpected canonical lease home\n" unless length($account_home) && $cache eq "$account_home/Library/Caches/app.readerpod.xcode";
sub refuse { die "ReaderPod build refused: $_[0]\n" }
sub directory {
    my ($path) = @_;
    refuse("linked or non-directory managed path") if -l $path || (-e $path && !-d $path);
    return if -d $path;
    make_path($path, { mode => 0700 });
}
sub headroom {
    my ($volume) = @_;
    my $raw = capture_probe('/bin/df', '-kP', $volume) // refuse("disk capacity probe");
    my ($heading, $row) = split /\n/, $raw;
    $row //= '';
    my @fields = split ' ', $row;
    refuse("cannot confirm 30 GiB free") unless ($fields[3] // '') =~ /\A[0-9]+\z/ && $fields[3] >= 31457280;
}
sub nearest_volume {
    my ($target) = @_;
    my $path = '';
    my $nearest = '/';
    for my $component (grep length, split('/', $target)) {
        $path .= "/$component";
        refuse("linked managed volume path") if -l $path;
        last unless -e $path;
        refuse("non-directory managed volume path") unless -d $path;
        $nearest = $path;
    }
    return $nearest;
}
sub volumes_have_headroom {
    my @paths = ($derived, "$derived/Build/Products", "$derived/Build/Intermediates.noindex",
                 "$derived/SourcePackages", "$derived/PackageCache", $scratch, "$cache/CompilationCache.noindex");
    if (length($result)) {
        my $parent = $result;
        $parent =~ s{/[^/]+\z}{};
        push @paths, $parent;
    }
    my %seen;
    for my $path (@paths) {
        my $dir = nearest_volume($path);
        my $device = (stat($dir))[0] // refuse("cannot determine output volume");
        headroom($dir) unless $seen{$device}++;
    }
}
sub safe_id {
    my ($path, $private) = @_;
    my @st = lstat($path);
    return unless @st && !-l $path && -d _ && $st[4] == $>;
    return if $private ? (($st[2] & 0777) != 0700) : (($st[2] & 022) != 0);
    return "$st[0]:$st[1]";
}
my @cache_dirs = ($account_home, "$account_home/Library", "$account_home/Library/Caches", $cache);
my $cache_id;
sub cache_identity {
    return join '/', map { safe_id($_, 0) // refuse("unowned/writable cache ancestry") } @cache_dirs;
}
sub same_lease {
    my ($path, $fh) = @_;
    my @opened = stat($fh);
    my @named = lstat($path);
    return @opened && @named && -f $fh && !-l $path && $opened[3] == 1 && $opened[4] == $> &&
        $opened[0] == $named[0] && $opened[1] == $named[1];
}
sub reap_until {
    my ($pid, $deadline) = @_;
    while (clock_gettime(CLOCK_MONOTONIC) < $deadline) {
        my $wait = waitpid($pid, WNOHANG);
        return $? if $wait == $pid;
        return if $wait < 0;
        sleep(0.03);
    }
    return;
}
sub stop_probe {
    my ($pid, $isolated_group) = @_;
    # Forked by this wrapper, never an observed third-party PID.
    kill('TERM', -$pid) if $isolated_group;
    kill('TERM', $pid);
    return if defined reap_until($pid, clock_gettime(CLOCK_MONOTONIC) + 0.25);
    kill('KILL', -$pid) if $isolated_group;
    kill('KILL', $pid);
    reap_until($pid, clock_gettime(CLOCK_MONOTONIC) + 0.25);
}
sub capture_probe {
    my (@args) = @_;
    # Optional classification shared by the device inventory and process snapshot.
    my $diagnostic = ref($args[0]) eq 'SCALAR' ? shift @args : undef;
    $$diagnostic = 'probe_failed' if $diagnostic;
    my $deadline = clock_gettime(CLOCK_MONOTONIC) + 4;
    if (defined($process_scan_deadline) && $process_scan_deadline < $deadline) {
        $deadline = $process_scan_deadline;
    }
    unless (clock_gettime(CLOCK_MONOTONIC) < $deadline) {
        $$diagnostic = 'probe_timeout' if $diagnostic;
        return;
    }
    pipe(my $out, my $writer) or return;
    my $pid = fork();
    return unless defined $pid;
    if (!$pid) {
        defined(setpgid(0, 0)) or POSIX::_exit(1);
        close($out);
        open(STDOUT, '>&', $writer) or POSIX::_exit(1);
        close($writer);
        exec { $args[0] } @args or POSIX::_exit(1);
    }
    close($writer);
    my $fd = IO::Select->new($out);
    my $value = '';
    my $read_failed;
    while (clock_gettime(CLOCK_MONOTONIC) < $deadline) {
        my $remaining = $deadline - clock_gettime(CLOCK_MONOTONIC);
        last if $remaining <= 0 || !$fd->can_read($remaining);
        my $n = sysread($out, my $chunk, 4096);
        if (!defined $n) {
            $read_failed = 1;
            last;
        }
        if ($n == 0) {
            close($out);
            my $status = reap_until($pid, $deadline);
            return $status == 0 ? $value : undef if defined $status;
            last;
        }
        $value .= $chunk;
        if (length($value) > 4 * 1024 * 1024) {
            $read_failed = 1;
            last;
        }
    }
    if ($diagnostic && !$read_failed) {
        # Diagnostic timing must not change the existing refusal's status.
        local $!;
        local $?;
        $$diagnostic = 'probe_timeout' if clock_gettime(CLOCK_MONOTONIC) >= $deadline;
    }
    close($out) if defined fileno($out);
    stop_probe($pid, 1);
    return;
}
sub option_values {
    my ($flag, @args) = @_;
    my @out;
    for (my $i = 0; $i < @args; ++$i) {
        if ($args[$i] eq $flag) {
            push @out, ($args[++$i] // '');
        } elsif ($args[$i] =~ /\A\Q$flag\E=(.*)\z/s) {
            push @out, $1;
        }
    }
    return @out;
}
sub is_device_operation {
    return scalar grep { /\A(?:test|test-without-building|install)\z/ } @_;
}
sub performance_command {
    return scalar grep { /\A(?:ReaderPodReleasePerformance|ReleasePerformance)\z/ ||
        /\A-only-testing(?::|=).*ReaderPodPerformanceUITests(?:\/|\z)/ } @_;
}
sub inventory {
    my ($diagnostic) = @_;
    my $raw = capture_probe(($diagnostic ? ($diagnostic) : ()), '/usr/bin/xcrun', 'xcdevice', 'list', '--timeout', '2');
    unless (defined $raw) {
        $$diagnostic = $$diagnostic eq 'probe_timeout' ? 'inventory_timeout' : 'inventory_failed' if $diagnostic;
        return;
    }
    my $devices = eval { decode_json($raw) };
    return $devices if ref($devices) eq 'ARRAY';
    $$diagnostic = 'inventory_invalid' if $diagnostic;
    return;
}
sub selected_simulator_is_booted {
    my ($id) = @_;
    my $raw = capture_probe('/usr/bin/xcrun', 'simctl', 'list', 'devices', 'booted', '--json');
    return unless defined $raw;
    my $state = eval { decode_json($raw) };
    return unless ref($state) eq 'HASH' && ref($state->{devices}) eq 'HASH';
    my @matches;
    for my $runtime (values %{$state->{devices}}) {
        next unless ref($runtime) eq 'ARRAY';
        push @matches, grep { ref($_) eq 'HASH' && lc($_->{udid} // '') eq lc($id) &&
            ($_->{state} // '') eq 'Booted' && $_->{isAvailable} } @$runtime;
    }
    return @matches == 1;
}
sub device_destination {
    my ($raw, $devices, $diagnostic) = @_;
    return unless ref($devices) eq 'ARRAY';
    $$diagnostic = 'destination_invalid' if $diagnostic;
    my %wanted;
    for my $field (split /,/, $raw) {
        my ($key, $value) = split /=/, $field, 2;
        return if !defined($value) || $value eq '' || exists $wanted{$key};
        $wanted{$key} = $value;
    }
    my %platform = ('iOS' => 'com.apple.platform.iphoneos',
                    'iOS Simulator' => 'com.apple.platform.iphonesimulator');
    my $platform = $wanted{platform} // '';
    return unless exists $platform{$platform};
    return if grep { !/\A(?:platform|id|name|OS|arch)\z/ } keys %wanted;
    return unless exists $wanted{id} || exists $wanted{name};
    my @matched;
    for my $device (@$devices) {
        next unless ref($device) eq 'HASH' && $device->{available} &&
            ($device->{platform} // '') eq $platform{$platform};
        my $id = $device->{identifier} // '';
        next unless $id =~ /\A(?:[A-Fa-f0-9]{8}-[A-Fa-f0-9]{16}|[A-Fa-f0-9]{40}|[A-Fa-f0-9]{8}(?:-[A-Fa-f0-9]{4}){3}-[A-Fa-f0-9]{12})\z/;
        next if exists($wanted{id}) && lc($wanted{id}) ne lc($id);
        next if exists($wanted{name}) && $wanted{name} ne ($device->{name} // '');
        if (exists($wanted{OS}) && $wanted{OS} ne 'latest') {
            my $version = $device->{operatingSystemVersion} // '';
            next unless $version =~ /\A\Q$wanted{OS}\E(?:\s|\z)/;
        } elsif (exists($wanted{name}) && !exists($wanted{id}) && ($wanted{OS} // '') eq 'latest') {
            # Never infer which advertised "latest" simulator Xcode would use.
            next;
        }
        next if exists($wanted{arch}) && $wanted{arch} ne ($device->{architecture} // '');
        push @matched, $id;
    }
    unless (@matched == 1) {
        $$diagnostic = @matched ? 'destination_ambiguous' : 'destination_no_match' if $diagnostic;
        return;
    }
    return [$platform, $matched[0]];
}
sub peer_arguments {
    my ($pid) = @_;
    my $raw = capture_probe('/bin/ps', '-ww', '-p', $pid, '-o', 'command=');
    return unless defined($raw) && $raw =~ /\S/ && $raw !~ /[\r\n].*\S/s;
    # macOS ps can print this platform value without quoting the space.
    $raw =~ s/platform=iOS Simulator(?=,|\s|$)/platform=ReaderPodSimulatorPlatform/g;
    my @argv = eval { shellwords($raw) };
    return unless @argv && $argv[0] =~ m{(?:\A|/)xcodebuild\z};
    shift @argv;
    s/platform=ReaderPodSimulatorPlatform/platform=iOS Simulator/g for @argv;
    return \@argv;
}
sub canonical_output {
    my ($path) = @_;
    return unless $path =~ m{\A/[^\r\n]+\z} && $path !~ m{(?:/\.\.?(?:/|\z)|//|/\z)};
    my $cursor = '';
    for my $part (grep length, split '/', $path) {
        $cursor .= "/$part";
        return if -l $cursor;
    }
    return $path;
}
sub overlaps_output {
    my ($left, $right) = map { lc($_) } @_;
    return $left eq $right || index($left, "$right/")==0 || index($right, "$left/")==0;
}
sub process_table {
    my ($diagnostic) = @_;
    my $probe;
    my $raw = capture_probe(($diagnostic ? (\$probe) : ()), '/bin/ps', '-axo', 'pid=,ppid=,comm=');
    unless (defined $raw) {
        $$diagnostic = $probe eq 'probe_timeout' ? 'process_probe_timeout' : 'process_probe_failed' if $diagnostic;
        return;
    }
    my %rows;
    for my $line (split /\n/, $raw) {
        unless ($line =~ /^\s*(\d+)\s+(-?\d+)\s+(\S.*?)\s*$/) {
            $$diagnostic = 'process_invalid_row' if $diagnostic;
            return;
        }
        my ($pid, $parent, $name) = ($1, $2, $3);
        if (exists $rows{$pid}) {
            $$diagnostic = 'process_duplicate_pid' if $diagnostic;
            return;
        }
        $name =~ s{.*/}{};
        $rows{$pid} = [$parent, $name];
    }
    return \%rows if exists $rows{$$};
    $$diagnostic = 'process_guard_missing' if $diagnostic;
    return;
}
sub descends_from {
    my ($rows, $pid, $root_pid) = @_;
    my %seen;
    while (exists($rows->{$pid}) && !$seen{$pid}++) {
        return 1 if $pid == $root_pid;
        $pid = $rows->{$pid}[0];
    }
    return 0;
}
sub observed_build_outputs {
    my ($info) = @_;
    return unless defined($info);
    my %roots;
    my $access = '';
    for my $line (split /\n/, $info) {
        $access = '' if $line =~ /^f/;
        $access = $1 if $line =~ /^a(.)$/;
        next unless $access =~ /^[wu]$/;
        if ($line =~ m{^n(/.+?)/Build/(?:Products|Intermediates\.noindex)/}) {
            my $root = canonical_output($1) // return;
            $roots{$root} = 1;
        }
    }
    return sort keys %roots;
}
sub peer_fd_is_lease {
    my ($files, $path, $device, $inode) = @_;
    return unless defined $files;
    for my $fd (split /(?:^|\n)f[^\n]+\n/, $files) {
        next unless $fd =~ /^n\Q$path\E$/m;
        my @devices = $fd =~ /^D(0x[A-Fa-f0-9]+|[0-9]+)$/mg;
        my @inodes = $fd =~ /^i([0-9]+)$/mg;
        next unless @devices == 1 && @inodes == 1;
        my $peer_device = $devices[0] =~ /^0x/ ? hex($devices[0]) : 0 + $devices[0];
        return 1 if $peer_device == $device && $inodes[0] eq "$inode";
    }
    return;
}
sub peer_output_lease {
    my ($path, $files, $parent) = @_;
    return unless $path =~ m{\A(.+)/DerivedData\z};
    my $identity = safe_id($1, 0) // return;
    my $lease_path = "$cache/output-" . sha256_hex($identity) . ".lock";
    sysopen(my $probe, $lease_path, O_RDONLY | O_NOFOLLOW) or return;
    return unless same_lease($lease_path, $probe);
    my ($device, $inode) = (stat($probe))[0, 1];
    return unless defined($device) && defined($inode);
    # Require identity of the descriptor opened by the peer or its supervisor,
    # not just a name that may now refer to a replacement inode.
    if (!peer_fd_is_lease($files, $lease_path, $device, $inode)) {
        $files = capture_probe('/usr/sbin/lsof', '-nP', '-a', '-p', $parent, '-FfDin');
        return unless peer_fd_is_lease($files, $lease_path, $device, $inode);
    }
    for (1..3) {
        return unless same_lease($lease_path, $probe);
        return if flock($probe, LOCK_SH | LOCK_NB);
        my $error = 0 + $!;
        return same_lease($lease_path, $probe) if $error == EWOULDBLOCK || $error == EAGAIN;
        return unless $error == EINTR;
        sleep(0.04);
    }
    return;
}
sub peer_conflict {
    my ($own_device, $exclusive, $owned_pid, $diagnostic) = @_;
    $$diagnostic = undef if $diagnostic;
    local $process_scan_deadline = clock_gettime(CLOCK_MONOTONIC) + 6;
    my $rows = process_table($diagnostic) // return "unverified local process table";
    my $devices;
    my @unparented_compilers;
    my @proven_peer_outputs;
    for my $pid (sort { $a <=> $b } keys %$rows) {
        my ($ppid, $name) = @{$rows->{$pid}};
        next if defined($owned_pid) && descends_from($rows, $pid, $owned_pid);
        if ($name =~ /\A(?:swift-frontend|clang|clang-cc1)\z/) {
            my $p = $ppid;
            my %seen;
            while (exists($rows->{$p}) && !$seen{$p}++ && $rows->{$p}[1] ne 'xcodebuild') {
                $p = $rows->{$p}[0];
            }
            push @unparented_compilers, $pid unless exists($rows->{$p}) && $rows->{$p}[1] eq 'xcodebuild';
            next;
        }
        next unless $name eq 'xcodebuild';
        my $argv = peer_arguments($pid);
        if (!defined($argv)) {
            my $latest = process_table($diagnostic) // return "unverified local process table";
            next unless exists $latest->{$pid};
            return "unverified active Xcode command";
        }
        my $writing = grep { /\A(?:build|build-for-testing|test|test-without-building|archive|analyze|install|clean|-resolvePackageDependencies)\z/ } @$argv;
        next if !$writing && @$argv == 1 && $argv->[0] =~ /\A-(?:version|showsdks)\z/;
        return "performance requires a quiet host" if $exclusive || performance_command(@$argv);
        return "unverified external Xcode output settings" if grep {
            /\A(?:-xcconfig(?:=|\z)|-resultStreamPath|-archivePath|-exportPath|-xctestrun|SYMROOT=|OBJROOT=|DSTROOT=|BUILD_DIR=|BUILD_ROOT=|CONFIGURATION_BUILD_DIR=|CONFIGURATION_TEMP_DIR=|DERIVED_DATA_DIR=|CACHE_ROOT=|SHARED_PRECOMPS_DIR=)/
        } @$argv;
        my @paths = option_values('-derivedDataPath', @$argv);
        my $files = capture_probe('/usr/sbin/lsof', '-nP', '-p', $pid, '-FfaDin');
        my @observed = observed_build_outputs($files);
        if (!@paths) {
            return "unverified external DerivedData path" unless @observed == 1;
            @paths = @observed;
        }
        return "unverified external DerivedData path" unless @paths == 1;
        my $declared = canonical_output($paths[0]) // return "unverified external DerivedData path";
        return "shared actual writable output" if grep { overlaps_output($_, $derived) } @observed;
        return "unverified external output identity" unless
            (@observed == 1 && lc($observed[0]) eq lc($declared)) ||
            (!@observed && peer_output_lease($declared, $files, $ppid));
        push @proven_peer_outputs, $declared;
        push @paths, option_values('-resultBundlePath', @$argv),
            option_values('-clonedSourcePackagesDirPath', @$argv), option_values('-packageCachePath', @$argv);
        for my $path (@paths) {
            my $canonical = canonical_output($path) // return "unverified external output path";
            return "shared writable output" if overlaps_output($canonical, $derived);
        }
        my @destinations = option_values('-destination', @$argv);
        # An explicitly target-less compile has no device use. A raw Xcode
        # test, or any declared iOS destination, must be positively resolved.
        next if !$own_device && !is_device_operation(@$argv);
        next if !is_device_operation(@$argv) && @destinations == 1 && $destinations[0] =~ m{\Ageneric/platform=iOS(?: Simulator)?\z};
        if (is_device_operation(@$argv) || @destinations) {
            return "unknown active iOS destination" unless @destinations == 1;
            $devices //= inventory();
            my $target = device_destination($destinations[0], $devices) // return "unknown active iOS destination";
            return "same active iOS destination" if $own_device &&
                lc($target->[1]) eq lc($own_device->[1]);
        }
    }
    for my $pid (@unparented_compilers) {
        return "performance requires a quiet host" if $exclusive;
        my @observed = observed_build_outputs(capture_probe('/usr/sbin/lsof', '-nP', '-p', $pid, '-Ffan'));
        return "unverified detached compiler output" unless @observed &&
            !grep { my $path = $_; !grep { lc($path) eq lc($_) } @proven_peer_outputs } @observed;
    }
    return;
}
sub lock_handle {
    my ($path, $mode, $deadline) = @_;
    sysopen(my $lease, $path, O_CREAT | O_RDWR | O_NOFOLLOW, 0600)
        or refuse("cannot acquire managed lease");
    my @locked = stat($lease);
    refuse("unexpected lease owner/type") unless -f $lease && $locked[4] == $> && $locked[3] == 1;
    while (!flock($lease, $mode | LOCK_NB)) {
        my $error = 0 + $!;
        refuse("managed lease operation failed") unless $error == EWOULDBLOCK || $error == EAGAIN || $error == EINTR;
        refuse("managed build queue wait expired") unless clock_gettime(CLOCK_MONOTONIC) < $deadline;
        sleep($error == EINTR ? 0.04 : 0.35);
    }
    refuse("managed lease or ancestry changed") unless cache_identity() eq $cache_id && same_lease($path, $lease);
    return $lease;
}
sub diagnostic_suffix {
    my ($reason) = @_;
    return defined $reason ? " [reason=$reason]" : '';
}
sub queue_until_clear {
    my ($target, $exclusive, $deadline) = @_;
    my $last = '';
    my $diagnostic;
    while (my $reason = peer_conflict($target, $exclusive, undef, \$diagnostic)) {
        if ($reason ne $last) {
            print STDERR "ReaderPod build waiting: $reason", diagnostic_suffix($diagnostic), "\n";
            $last = $reason;
        }
        refuse("protected local queue wait expired") unless clock_gettime(CLOCK_MONOTONIC) < $deadline;
        sleep(0.5);
    }
}
sub validate_result {
    return unless length $result;
    refuse("result bundle is outside worktree TestResults")
        unless $result =~ m{\A\Q$derived/TestResults/\E[^/\r\n]+(?:/[^/\r\n]+)*\.xcresult\z};
    my $cursor = $root;
    my @parts = split '/', substr($result, length($root) + 1);
    for my $part (@parts) {
        refuse("noncanonical result path") if $part eq '.' || $part eq '..';
        $cursor .= "/$part";
        refuse("linked result path") if -l $cursor;
        refuse("non-directory result parent") if $cursor ne $result && -e $cursor && !-d $cursor;
    }
    refuse("existing result bundle") if -e $result;
}
sub marker {
    my ($run, $name, $write) = @_;
    my $path = "$run/$name";
    if (defined $write) {
        sysopen(my $fh, $path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600) or return;
        print {$fh} $write or return;
        return close($fh);
    }
    return if -l $path || !-f $path;
    sysopen(my $fh, $path, O_RDONLY | O_NOFOLLOW) or return;
    my @st = stat($fh);
    return unless -f $fh && $st[3] == 1 && $st[4] == $> && $st[7] <= 160;
    return scalar(<$fh>);
}
my $owned = '.readerpod-managed-v1';
my $closed = '.readerpod-completed-v1';
my $drained = '.readerpod-drained-v1';
sub run_stamp {
    my ($run, $scratch_id, $pid) = @_;
    return unless $run =~ m{/run-([a-zA-Z0-9_]{10})\z};
    my $token = $1;
    return unless (safe_id($scratch, 1) // "") eq $scratch_id;
    my $run_id = safe_id($run, 1) // return;
    return unless (split /:/, $run_id)[0] eq (split /:/, $scratch_id)[0];
    return "readerpod-v1 $token $scratch_id $run_id $pid\n";
}
sub reap_completed_empty {
    my ($run, $scratch_id, $pid) = @_;
    my $stamp = run_stamp($run, $scratch_id, $pid) // return;
    return unless (marker($run, $owned) // "") eq $stamp &&
                  (marker($run, $closed) // "") eq $stamp;
    # rmdir cannot erase a newly appearing file.
    opendir(my $dir, $run) or return;
    my %allowed = map { $_ => 1 } ('.', '..', $owned, $closed, $drained);
    my $safe = 1;
    while (defined(my $entry = readdir($dir))) {
        if (!$allowed{$entry}) { $safe = 0; last; }
    }
    closedir($dir);
    return unless $safe && (run_stamp($run, $scratch_id, $pid) // "") eq $stamp;
    return unless (marker($run, $owned) // "") eq $stamp &&
                  (marker($run, $closed) // "") eq $stamp;
    for my $name ($drained, $closed, $owned) {
        return unless can_reclaim() && unlink("$run/$name");
    }
    return can_reclaim() && rmdir $run;
}

# Walk only this invocation's scratch, using directory handles to keep all
# lookups relative even if an ancestor is renamed. The validation-only pass
# refuses unknown, linked, mounted, or retained-evidence objects before any unlink.
sub disposable_tree {
    my ($directory, $device, $remaining, $depth, $apply, $relative, $inventory) = @_;
    my $root_level = $relative eq '';
    return unless can_reclaim() && $depth <= 32 && chdir($directory);
    opendir(my $list, '.') or return;
    my @entries = grep { $_ ne '.' && $_ ne '..' } readdir($list);
    closedir($list) or return;
    @entries = sort grep { !$root_level || ($_ ne $owned && $_ ne $closed && $_ ne $drained) } @entries;
    my $listing = join("\0", @entries);
    if ($apply) {
        return unless exists($inventory->{"D:$relative"}) && $inventory->{"D:$relative"} eq $listing;
    } else {
        $inventory->{"D:$relative"} = $listing;
    }
    for my $entry (@entries) {
        return if !can_reclaim() || --$$remaining < 0 || $entry =~ /[\r\n]/;
        # Result bundles/archives are never discarded, even if a tool places
        # them in TMPDIR rather than the normal, separately fenced output.
        return if $entry =~ /\.(?:xcresult|xcarchive|ipa|dsym|ips|crash|trace|p12|pem|cer|mobileprovision)\z/i;
        my @seen = lstat($entry);
        return unless @seen && $seen[0] == $device && $seen[4] == $>;
        my $key = "$relative/$entry";
        my $identity = join(':', @seen[0,1,2,3,4,7,9,10]);
        if ($apply) {
            return unless exists($inventory->{"E:$key"}) && $inventory->{"E:$key"} eq $identity;
        } else {
            $inventory->{"E:$key"} = $identity;
        }
        if (S_ISDIR($seen[2])) {
            sysopen(my $inner, $entry, O_RDONLY | O_NOFOLLOW) or return;
            my @actual = stat($inner);
            return unless @actual && S_ISDIR($actual[2]) &&
                $actual[0] == $seen[0] && $actual[1] == $seen[1] && $actual[4] == $>;
            my $ok = disposable_tree($inner, $device, $remaining, $depth+1, $apply, $key, $inventory);
            return unless chdir($directory) && $ok;
            if ($apply) {
                my @again = lstat($entry);
                return unless @again && S_ISDIR($again[2]) &&
                    $again[0] == $seen[0] && $again[1] == $seen[1] && can_reclaim() && rmdir($entry);
            }
        } else {
            return unless S_ISREG($seen[2]) && $seen[3] == 1;
            if ($apply) {
                my @again = lstat($entry);
                return unless @again && S_ISREG($again[2]) && $again[3] == 1 &&
                    $again[0] == $seen[0] && $again[1] == $seen[1] && can_reclaim() && unlink($entry);
            }
        }
    }
    return 1;
}

sub reclaim_current_disposable {
    my ($run, $scratch_id, $supervisor) = @_;
    return unless can_reclaim();
    my $stamp = run_stamp($run, $scratch_id, $supervisor) // return;
    return unless (marker($run, $owned) // "") eq $stamp &&
                  (marker($run, $closed) // "") eq $stamp &&
                  (marker($run, $drained) // "") eq $stamp;
    # lsof returns 1 for no files. Any warning, failure, timeout or partial
    # observation is not an idle receipt; existing bounded probe reaps its child.
    my $quiet = capture_probe('/bin/sh', '-c',
        'out=$("$1" -nP -t +D "$2" 2>&1); rc=$?; [ "$rc" -eq 1 ] && [ -z "$out" ] && printf QUIET',
        'readerpod-scratch-idle', '/usr/sbin/lsof', $run);
    return unless can_reclaim() && defined($quiet) && $quiet eq 'QUIET';
    sysopen(my $origin, '.', O_RDONLY | O_NOFOLLOW) or return;
    sysopen(my $directory, $run, O_RDONLY | O_NOFOLLOW) or return;
    my @pin = stat($directory);
    return unless @pin && S_ISDIR($pin[2]) && "$pin[0]:$pin[1]" eq (safe_id($run, 1) // "");
    my $limit = 20000;
    my %inventory;
    my $eligible = disposable_tree($directory, $pin[0], \$limit, 0, 0, '', \%inventory);
    chdir($origin) or refuse('cannot restore worktree during scratch reclamation');
    return unless $eligible && (run_stamp($run, $scratch_id, $supervisor) // "") eq $stamp &&
        (marker($run, $owned) // "") eq $stamp && (marker($run, $closed) // "") eq $stamp &&
        (marker($run, $drained) // "") eq $stamp;
    $limit = 20000;
    my $cleaned = disposable_tree($directory, $pin[0], \$limit, 0, 1, '', \%inventory);
    chdir($origin) or refuse('cannot restore worktree after scratch reclamation');
    return unless $cleaned;
    return reap_completed_empty($run, $scratch_id, $supervisor);
}

if ($maintenance) {
    # Only this worktree, never create a build, cache tree or scratch directory.
    exit 0 unless -e $scratch || -l $scratch;
    safe_id($derived, 0) // refuse("unowned/writable DerivedData");
    my $scratch_id = safe_id($scratch, 1) // refuse("scratch root must be private and owned");
    my $root_identity = safe_id($root, 0) // refuse("unowned/writable worktree root");
    $cache_id = cache_identity();
    my $deadline = clock_gettime(CLOCK_MONOTONIC) + 5;
    local $cleanup_deadline = $deadline;
    local $SIG{INT} = local $SIG{TERM} = sub { $cleanup_interrupted = 1 };
    my @leases = (
        lock_handle("$cache/managed-build-v1.lock", LOCK_SH, $deadline),
        lock_handle("$cache/output-" . sha256_hex($root_identity) . ".lock", LOCK_EX, $deadline),
    );
    opendir(my $listing, $scratch) or refuse("cannot list owned scratch");
    my @runs;
    while (can_reclaim() && defined(my $name = readdir($listing))) {
        push @runs, $name if $name =~ /\Arun-[A-Za-z0-9_]{10}\z/;
    }
    closedir($listing);
    my $removed = 0;
    for my $name (sort @runs) {
        last unless can_reclaim();
        my $run = "$scratch/$name";
        next unless safe_id($run, 1);
        my $receipt = marker($run, $drained) // next;
        my ($supervisor) = $receipt =~ / ([1-9][0-9]{0,9})\n\z/;
        next unless defined($supervisor);
        my @attested = lstat("$run/$drained");
        next unless @attested && time - $attested[9] >= 3600;
        local $! = 0;
        next if kill(0, $supervisor) || $! != ESRCH;
        local $process_scan_deadline = $deadline;
        ++$removed if reclaim_current_disposable($run, $scratch_id, $supervisor);
    }
    print "ReaderPod scratch fallback: reclaimed $removed completed runs\n";
    exit($cleanup_interrupted ? 75 : 0);
}

# Preflight also runs in the wrapper: there's no mutable command-line/env floor.
validate_result();
volumes_have_headroom();
my @test_destinations = option_values('-destination', @command);
my $device_operation = is_device_operation(@command);
my $exclusive = performance_command(@command);
my $device;
if ($device_operation) {
    refuse("use exactly one verified iOS test destination") unless @test_destinations == 1;
    my $diagnostic;
    my $devices = inventory(\$diagnostic);
    $device = device_destination($test_destinations[0], $devices, \$diagnostic)
        // refuse("test destination did not resolve to one available device; use an exact ID [reason=$diagnostic]");
    refuse("selected simulator must already be booted; the wrapper never boots one")
        if $device->[0] eq 'iOS Simulator' && !selected_simulator_is_booted($device->[1]);
    my $exact = "platform=$device->[0],id=$device->[1]";
    for (my $i = 0; $i < @command; ++$i) {
        if ($command[$i] eq '-destination') { $command[++$i] = $exact; }
        elsif ($command[$i] =~ /\A-destination=/) { $command[$i] = "-destination=$exact"; }
    }
    for my $p (['-parallel-testing-enabled', 'NO'],
               ['-maximum-parallel-testing-workers', '1'],
               ['-maximum-concurrent-test-simulator-destinations', '1']) {
        my @v = option_values($p->[0], @command);
        refuse("managed local testing is serial on one device") if @v > 1 || (@v && $v[0] ne $p->[1]);
        push @command, @$p unless @v;
    }
}

for my $dir (@cache_dirs) {
    if (-e $dir || -l $dir) { safe_id($dir, 0) // refuse("unowned/writable cache ancestry"); }
    else { directory($dir); }
}
$cache_id = cache_identity();
my $deadline = clock_gettime(CLOCK_MONOTONIC) + 180;
# Legacy wrappers insist on exclusive access to this same inode. Modern
# functional work takes it shared; performance keeps it exclusive.
my @leases = (lock_handle("$cache/managed-build-v1.lock", $exclusive ? LOCK_EX : LOCK_SH, $deadline));
my $root_identity = safe_id($root, 0) // refuse("unowned/writable worktree root");
push @leases, lock_handle("$cache/device-" . sha256_hex(lc($device->[1])) . ".lock", LOCK_EX, $deadline) if $device;
push @leases, lock_handle("$cache/output-" . sha256_hex($root_identity) . ".lock", LOCK_EX, $deadline);
# The durable leases follow the owned Xcode child if the supervisor dies.
for my $lease (@leases) {
    fcntl($lease, F_SETFD, 0) or refuse("cannot preserve managed lease");
}
queue_until_clear($device, $exclusive, $deadline);
volumes_have_headroom();
directory($derived);
directory($scratch);
my $scratch_id = safe_id($scratch, 1) // refuse("scratch root must be private and owned");
# A result bundle stays outside scratch and is never reaped by this helper.
validate_result();
if (length $result) {
    my $parent = $result;
    $parent =~ s{/[^/]+\z}{};
    make_path($parent);
}
my $run = tempdir('run-XXXXXXXXXX', DIR => $scratch, CLEANUP => 0);
my $stamp = run_stamp($run, $scratch_id, $$) // refuse("cannot pin new scratch");
marker($run, $owned, $stamp) or refuse("cannot mark new scratch");
local $ENV{TMPDIR} = "$run/";
# Serialize only the final inspect→spawn handoff. Compatible builds are not
# serialized once the selected device and output leases have been acquired.
my $admission;
while (1) {
    $admission = lock_handle("$cache/admission-v1.lock", LOCK_EX, $deadline);
    last unless peer_conflict($device, $exclusive, undef);
    close($admission);
    queue_until_clear($device, $exclusive, $deadline);
}
refuse("selected simulator is no longer booted")
    if $device && $device->[0] eq 'iOS Simulator' && !selected_simulator_is_booted($device->[1]);
my $requested_stop = 0;
local $SIG{INT} = local $SIG{TERM} = sub { $requested_stop = $cleanup_interrupted = 1 };
pipe(my $exec_read, my $exec_write) or refuse("cannot create managed launch handshake");
fcntl($exec_write, F_SETFD, FD_CLOEXEC) or refuse("cannot protect managed launch handshake");
my $child = fork();
defined($child) or refuse("cannot start owned Xcode process");
if (!$child) {
    close($exec_read);
    if (!defined setpgid(0, 0)) {
        syswrite($exec_write, "group");
        POSIX::_exit(75);
    }
    local $SIG{INT} = 'DEFAULT';
    local $SIG{TERM} = 'DEFAULT';
    close($admission);
    exec { $command[0] } @command or do {
        syswrite($exec_write, "exec");
        POSIX::_exit(75);
    };
}
close($exec_write);
# Only close the admission lease after the child has exec'd or reported a
# bounded failure; an empty process-table sample is not startup evidence.
my $launch_probe;
my $launched = IO::Select->new($exec_read)->can_read(2) &&
    defined(sysread($exec_read, $launch_probe, 10)) && $launch_probe eq '';
close($exec_read);
close($admission);
if (!$launched) {
    stop_probe($child);
    refuse("owned Xcode did not complete its launch handshake");
}
my $status = 0;
my $stopped = 0;
my $stop_at;
my $volume_checked_at = clock_gettime(CLOCK_MONOTONIC);
while (1) {
    my $dead = waitpid($child, WNOHANG);
    if ($dead == $child) { $status = $?; last; }
    refuse("lost owned Xcode process status") if $dead < 0;
    my ($reason, $diagnostic);
    if (!$stopped) {
        $reason = "interrupted by caller" if $requested_stop;
        $reason //= peer_conflict($device, $exclusive, $child, \$diagnostic);
        my $now = clock_gettime(CLOCK_MONOTONIC);
        if ($now - $volume_checked_at >= 5) {
            $volume_checked_at = $now;
            $reason //= "managed volume fell below the disk floor" unless eval { volumes_have_headroom(); 1 };
        }
        if (defined($reason)) {
            # A peer probe may take time. Preserve the actual terminal child
            # status if it completed before the protected stop could apply.
            my $finished = waitpid($child, WNOHANG);
            if ($finished == $child) { $status = $?; last; }
            refuse("lost owned Xcode process status") if $finished < 0;
            print STDERR "ReaderPod protected stop (owned Xcode only): $reason", diagnostic_suffix($diagnostic), "\n";
            kill('INT', -$child);
            $stopped = 1;
            $stop_at = $now;
        }
    } elsif ($stopped == 1 && clock_gettime(CLOCK_MONOTONIC) - $stop_at >= 12) {
        kill('TERM', -$child);
        $stopped = 2;
    } elsif ($stopped == 2 && clock_gettime(CLOCK_MONOTONIC) - $stop_at >= 17) {
        kill('KILL', -$child);
        $stopped = 3;
    } elsif ($stopped == 3 && clock_gettime(CLOCK_MONOTONIC) - $stop_at >= 19) {
        # Even an uninterruptible child cannot hang this supervisor. Its
        # inherited leases and failed scratch receipt are left in place.
        print STDERR "ReaderPod could not reap its protected child; retaining its lease and scratch\n";
        exit 75;
    }
    sleep(0.5);
}
exit 75 if $stopped;

if (can_reclaim() && $status == 0 && (run_stamp($run, $scratch_id, $$) // "") eq $stamp &&
    marker($run, $closed, $stamp)) {
    # A successful waitpid is not proof that the child process group drained.
    local $! = 0;
    if (!kill(0, -$child) && $! == ESRCH && can_reclaim() && marker($run, $drained, $stamp)) {
        reclaim_current_disposable($run, $scratch_id, $$);
    }
}
# Failed or interrupted runs cannot be declared quiescent; retain scratch.
exit 1 if $status < 0;
exit(128 + ($status & 127)) if $status & 127;
exit($status >> 8);
