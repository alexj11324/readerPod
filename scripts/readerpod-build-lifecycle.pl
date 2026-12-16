#!/usr/bin/perl
use strict;
use warnings;
use Fcntl qw(:DEFAULT :flock);
use File::Path qw(make_path);
use Cwd qw(abs_path);
use File::Temp qw(tempdir);

die "Managed Xcode build refuses an inherited XCODE_XCCONFIG_FILE\n" if length($ENV{XCODE_XCCONFIG_FILE} // "");
my ($root, $cache, $result, @command) = @ARGV;
die "Expected managed Xcode command\n" unless @command >= 5 && $command[0] eq '/usr/bin/xcodebuild' &&
    $command[1] eq '-project' && $command[2] eq "$root/ios/ReaderPod.xcodeproj" &&
    $command[3] eq '-derivedDataPath' && $command[4] eq "$root/DerivedData" &&
    (abs_path($root) // "") eq $root;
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
    open(my $df, '-|', '/bin/df', '-kP', $volume) or refuse("disk capacity probe");
    my $heading = <$df>;
    my $row = <$df> // '';
    close($df) or refuse("disk capacity probe");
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
                 "$derived/SourcePackages", $scratch, "$cache/CompilationCache.noindex");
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
sub no_active_builder {
    for my $name (qw(xcodebuild swift-frontend clang clang-cc1)) {
        my $status = system('/usr/bin/pgrep', '-qx', $name);
        refuse("active or unverifiable build process") unless $status == (1 << 8);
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
    # No recursive deletion. Unknown or nonempty Xcode scratch is retained
    # even after normal exit. rmdir cannot erase a newly appearing file.
    opendir(my $dir, $run) or return;
    my %allowed = map { $_ => 1 } ('.', '..', $owned, $closed);
    my $safe = 1;
    while (defined(my $entry = readdir($dir))) {
        if (!$allowed{$entry}) { $safe = 0; last; }
    }
    closedir($dir);
    return unless $safe && (run_stamp($run, $scratch_id, $pid) // "") eq $stamp;
    return unless (marker($run, $owned) // "") eq $stamp &&
                  (marker($run, $closed) // "") eq $stamp;
    unlink "$run/$closed", "$run/$owned";
    rmdir $run;
}

# Preflight also runs in the wrapper: there's no mutable command-line/env floor.
validate_result();
volumes_have_headroom();
no_active_builder();
for my $dir (@cache_dirs) {
    if (-e $dir || -l $dir) { safe_id($dir, 0) // refuse("unowned/writable cache ancestry"); }
    else { directory($dir); }
}
my $cache_id = cache_identity();
my $lock_path = "$cache/managed-build-v1.lock";
sysopen(my $lease, $lock_path, O_CREAT | O_RDWR | O_NOFOLLOW, 0600)
    or refuse("cannot acquire local lease");
my @lock = stat($lease);
refuse("unexpected lease owner/type") unless -f $lease && $lock[4] == $> && $lock[3] == 1;
flock($lease, LOCK_EX | LOCK_NB) or refuse("another local ReaderPod builder holds the lease");
refuse("local lease or ancestry changed") unless cache_identity() eq $cache_id && same_lease($lock_path, $lease);
# Keep the lease descriptor through exec of the owned command. A killed
# supervisor must not allow the next run to clean while that child is alive.
$^F = fileno($lease) if fileno($lease) > $^F;
fcntl($lease, F_SETFD, 0) or refuse("cannot preserve build lease");
volumes_have_headroom();
no_active_builder();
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
my $status = system { $command[0] } @command;
if ($status == 0 && (run_stamp($run, $scratch_id, $$) // "") eq $stamp &&
    marker($run, $closed, $stamp)) {
    reap_completed_empty($run, $scratch_id, $$);
}
# Failed or interrupted runs cannot be declared quiescent; retain scratch.
exit 1 if $status < 0;
exit(128 + ($status & 127)) if $status & 127;
exit($status >> 8);
