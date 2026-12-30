#!/usr/bin/env perl

# 
# DXSpider Manager - installation, update and restore
#
# Installs DXSpider, updates existing installations from Git (mojo, test or another supported branch),
# and restores previous installations or supported backups. Preserves local
# configuration and data during updates, verifies candidates and manages
# service shutdown, startup and transactional rollback.
#
# Requirements: Linux, Perl >= 5.16.1 and the system tools checked by the
# manager. 
#
# Run as root; DXSpider itself runs under its configured account.
# The optional native C client is not built or managed by this program.
# Install/update require libssh >= 0.10.6 (libssh.so.4) and FFI::Platypus >= 2.00.
# This prepares dependencies only; SSH listeners remain an explicit SYSOP choice.
#
# Usage (from a directory outside the DXSpider installation):
#   perl dxspider-manager.pl          # Interactive production operations as root
#   perl dxspider-manager.pl --preview # Preview / preparation only
#   perl dxspider-manager.pl --live   # Explicit production mode (compatibility)
#   perl dxspider-manager.pl --help   # Command-line help
#
# Live operations require an interactive terminal and explicit confirmation.
# State and logs: /var/lib/dxs-manager/ (existing protected /var/log/dxs-manager/ retained).
# Optional: --startup-timeout=N (seconds per readiness phase; default 120).
#
# DXSpider copyright: Dirk Koopman G1TLH.
# DXSpider Manager: Kin EA3CV - version 2.0-rc35 - 2026-12-30.
#


use 5.016001;
use strict;
use warnings;
use Getopt::Long qw(GetOptions);
use Cwd qw(realpath);
use File::Basename qw(dirname basename);
use File::Spec;
use File::Path qw(remove_tree make_path);
use Fcntl qw(:flock :mode :DEFAULT);
use IO::Handle;
use IO::Select;
use IO::Socket::INET;
use Socket qw(AF_INET AF_INET6 inet_ntop);
use Digest::SHA qw(sha256_hex);
use JSON::PP;
use POSIX qw(WNOHANG setsid);
use Time::HiRes qw(sleep clock_gettime CLOCK_MONOTONIC alarm);
use Errno qw(ENOENT);

use constant VERSION => '2.0-rc35';

my $live_requested = 0;
my $preview_requested = 0;
my $live_enabled = 0;
my $normalize_update = 0; # explicitly approved, journaled candidate-only normalization
sub LIVE_ENABLED { return $live_enabled; }
my @persistent = qw(local local_data local_cmd filter connect scripts);
my @backup_empty = map {"local_data/$_"} qw(debug log tmp wcy wwv);
my @stop = qw(admin web spider);
my @start = reverse @stop;
my %units = (admin => 'dxweb-admin.service', web => 'dxweb.service', spider => 'dxspider.service');
my @remote = ('git://scm.dxcluster.org/spider', 'https://github.com/EA3CV/dxspider.git');
our $base = "";
my $check_remote = 0;
my $startup_timeout = 120;
our $readiness_deadline;
our $manual_launch_dir = '';
my ($spider_port, $web_port, $admin_port) = (0, 0, 0);
my ($mode, $installation, $branch, $backup, $allow_dirty, $fault, $role, $token, $reserve, $help,
    $probe_config) = ('interactive', '/spider', 'mojo', 0, 0, '', '', '', 0, 0, '');
my @scan_roots;
Getopt::Long::Configure(qw(no_auto_abbrev no_ignore_case));
GetOptions(
    'live'                  => \$live_requested,
     'preview'               => \$preview_requested,
    'scan-root=s@'          => \@scan_roots,
    'mode=s'                => \$mode,
    'installation=s'        => \$installation,
    'branch=s'              => \$branch,
    'base=s'                => \$base,
    'backup!'               => \$backup,
    'accept-local-changes!' => \$allow_dirty,
    'fault=s'               => \$fault,
    'role=s'                => \$role,
    'token=s'               => \$token,
    'reserve-gib=i'         => \$reserve,
    'probe-config=s'        => \$probe_config,
    'check-remote!'         => \$check_remote,
    'manual-launch-dir=s'   => \$manual_launch_dir,
    'spider-port=i'         => \$spider_port,
    'web-port=i'            => \$web_port,
    'admin-port=i'          => \$admin_port,
    'startup-timeout=i'     => \$startup_timeout,
    'help'                  => \$help
) or die "Invalid arguments\n";
die "Unexpected arguments\n" if @ARGV;
my $script = realpath($0) or die "Cannot resolve executable\n";
my $json = JSON::PP->new->canonical->ascii->allow_nonref(0);
my ($root, $work, $lock, $j, $fixture, $owner, $group);
my $systemd_fixture;
our $approved_services;
our $approved_probes;
our $transaction_error;
my $home_fs = 0; # owner-only filesystem worker for a user-owned parent
my $home_anchor;
my $fs_child = 0;
$| = 1;
umask 0077;
$ENV{LC_ALL} = 'C';
$ENV{PATH} = '/usr/sbin:/usr/bin:/sbin:/bin';
delete @ENV{grep { /\A(?:GIT_|XDG_CONFIG_HOME\z|XDG_CACHE_HOME\z|PERL5OPT|PERL5LIB|BASH_ENV|ENV\z)/ } keys %ENV};
$ENV{GIT_TERMINAL_PROMPT} = 0;
$ENV{GIT_CONFIG_NOSYSTEM} = 1;
$ENV{GIT_CONFIG_GLOBAL} = '/dev/null';
$ENV{GIT_OPTIONAL_LOCKS} = 0; # read-only status must not refresh the live index

# ==========================================================================
# 01. Common utilities and durable filesystem operations
# ==========================================================================

sub fail {
    die "ERROR: $_[0]\n"
}

# Report the actual executable and wait status without exposing arbitrary
# arguments (which may contain secrets). A timeout wrapper alone is not proof
# of a timeout; 124 can also be the child's own exit code.
sub command_failure_text {
    my ($status,@cmd)=@_;
    my $wrapped=@cmd && $cmd[0] eq 'timeout';
    splice(@cmd,0,2) if $wrapped && @cmd>=3;
    if (@cmd && $cmd[0] eq 'runuser') {
        my $i=0; ++$i while $i<@cmd && $cmd[$i] ne '--';
        splice(@cmd,0,$i+1) if $i<@cmd;
    }
    if (@cmd && $cmd[0] eq 'env') {
        shift @cmd;
        shift @cmd while @cmd && $cmd[0] =~ /\A[A-Za-z_][A-Za-z0-9_]*=/;
    }
    my $name=basename($cmd[0]//'unknown');
    if ($name eq 'git') {
        my $i=1;
        $i+=2 while $i+1<@cmd && ($cmd[$i] eq '-c' || $cmd[$i] eq '-C');
        $name.=" $cmd[$i]" if $i<@cmd && $cmd[$i] =~ /\A[a-z][a-z-]*\z/;
    }
    my $why=$status==-1?'execution/wait error':($status&127)?'signal '.($status&127):'exit '.($status>>8);
    $why.=' (timeout wrapper: deadline or child exit 124)' if $wrapped && $status==124*256;
    return "command failed: $name: $why";
}
sub run {
    my @cmd = @_;
    system { $cmd[0] } @cmd;
    fail(command_failure_text($?, @cmd)) if $? != 0
}

sub capture_status {
    my @cmd = @_;
    open my $h, '-|', @cmd or fail("exec $cmd[0]: $!");
    binmode $h;
    local $/;
    my $s = <$h>//'';
    close $h;
    return ($? == 0, $s)
}

sub capture {
    my ($ok, $s) = capture_status(@_);
    fail(command_failure_text($?, @_)) unless $ok;
    return $s
}

sub read_file {
    my ($p) = @_;
    open my $h, '<', $p or fail("read $p: $!");
    binmode $h;
    local $/;
    my $s = <$h>//'';
    close $h or fail("close $p: $!");
    return $s
}

sub optional_read {
    my ($p) = @_;
    open my $h, '<', $p or return '';
    local $/;
    my $s = <$h>//'';
    close $h;
    return $s
}

sub sync_dir {
    my ($p) = @_;
    open my $h, '<', $p or fail("open directory $p: $!");
    $h->sync or fail("sync directory $p: $!");
    close $h or fail("close $p: $!")
}

sub write_file {
    my ($p, $s) = @_;
    sysopen my $h, $p, O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW, 0600 or fail("create $p: $!");
    binmode $h;
    print {$h} $s or fail("write $p: $!");
    $h->flush or fail("flush $p: $!");
    $h->sync or fail("sync $p: $!");
    close $h or fail("close $p: $!")
}

sub atomic_write {
    my ($p, $s) = @_;
    my $tmp = "$p.next.$$";
    write_file($tmp, $s);
    rename($tmp, $p) or fail("rename $p: $!");
    sync_dir(dirname($p))
}

sub ident {
    my ($p) = @_;
    my @s = lstat($p);
    if (!@s) {
        return undef if $! == ENOENT;
        fail("lstat $p: $!")
    }
    fail("not a real directory: $p") unless S_ISDIR($s[2]);
    return "$s[0]:$s[1]"
}

sub same {
    defined($_[0]) && defined($_[1]) && $_[0] eq $_[1]
}

sub exists_path {
    -e $_[0] || -l $_[0]
}

sub move_tree {
    my ($a, $b) = @_;
    fail("occupied destination $b") if exists_path($b);
    rename($a, $b) or fail("rename $a -> $b: $!");
    sync_dir(dirname($a));
    sync_dir(dirname($b)) if dirname($a) ne dirname($b)
}

sub random_token {
    open my $h, '<', '/dev/urandom' or fail("urandom: $!");
    read($h, my $b, 24) == 24 or fail('urandom short read');
    close $h;
    return unpack('H*', $b)
}

sub checkpoint {
    my ($state) = @_;
    $j->{state} = $state;
    $j->{sequence} = 1+($j->{sequence}//0);
    $j->{updated} = time;
    atomic_write("$work/journal.json", $json->encode($j)."\n");
    print "STATE $state seq=$j->{sequence}\n"
}

sub inject {
    my ($point) = @_;
    return unless $fixture;
    if ($point eq 'new-renamed' && $fault eq 'sigkill-after-rename') {
        print "FAULT SIGKILL\n";
        kill 'KILL', $$;
        POSIX::_exit(74)
    }
    return unless $fault eq $point;
    print "FAULT $point\n";
    if ($point =~  /^(?:crash-|old-renamed|new-renamed|committed)/) {
        POSIX::_exit(73)
    }
    fail("injected $point")
}

sub under {
    my ($p, $r) = @_;
    return defined($p) && ($p eq $r || index($p, "$r/") == 0)
}

sub path_check {
    my ($p) = @_;
    fail("absolute canonical path required: $p") unless $p =~ m{\A/[^\x00-\x1f]+\z} && $p !~ m{(?:^|/)\.\.?(/|$)|//|/$};
    return $p
}

sub find_tool {
    my ($t) = @_;
    return (grep {-x $_ && !-d $_} map {"$_/$t"} split /:/, $ENV{PATH})[0]
}

# rsync < 3.1.3 does not interpret a negative modify-window correctly.
# The independent PAX SHA-256 manifest remains nanosecond-exact on every ABI.
sub rsync_window_from_version {
    my ($text) = @_;
    fail('cannot determine rsync version') unless defined($text)
        && $text =~ /\Arsync\s+version\s+([0-9]+)\.([0-9]+)\.([0-9]+)(?=\s|\z)/;
    my ($major,$minor,$patch) = (0+$1,0+$2,0+$3);
    return ($major > 3 || ($major == 3 && ($minor > 1 || ($minor == 1 && $patch >= 3))))
        ? '--modify-window=-1' : '--modify-window=0';
}
sub rsync_modify_window {
    return rsync_window_from_version(capture('rsync','--version'));
}

sub tools_check {
    for my $t (qw(git cp tar rsync df sync timeout stat rm)) {
        fail("missing tool $t") unless find_tool($t)
    }
    my $v = capture('rsync', '--version');
    fail('rsync lacks required metadata support') unless $v =~  /\bsymtimes\b/ && $v =~  /\bACLs\b/
        && $v =~  /\bxattrs\b/ && $v !~ /\bno (?:symtimes|ACLs|xattrs)\b/;
    fail('GNU tar required') unless capture('tar', '--version') =~  /GNU tar/;
    fail('GNU cp required') unless capture('cp', '--version') =~  /GNU coreutils/;
    if (!$fixture && defined($owner) && $owner != $>) {
        fail('runuser missing') unless find_tool('runuser')
    }
}

# Only a contiguous, protected root-owned ancestor may contain the durable
# lock/journal. The remaining path must belong to a single non-root account.
# We do NOT chown/chmod the user's HOME or trust a journal located inside it.

# Only accept group-write on a non-root ancestor if its group is private to
# that account. Refuse directory ACLs and external/non-enumerable NSS sources.
# Root-owned ancestors remain subject to the original strict policy.
sub private_sysop_group {
    my ($path, $uid, $gid, $reason, $root_group_check) = @_;
    my $reject = sub { $$reason = $_[0] if $reason; return 0; };
    return $reject->('invalid account for private group verification')
        unless ($uid > 0 && $gid > 0) || ($root_group_check && $uid == 0 && $gid >= 0);
    my @pw = getpwuid($uid);
    my @gr = getgrgid($gid);
    return $reject->('account or group not resolved') unless @pw && @gr;
    my $nss = optional_read('/etc/nsswitch.conf');
    for my $db (qw(passwd group initgroups)) {
        my @rules = $nss =~ /^[ \t]*\Q$db\E[ \t]*:[ \t]*([^#\n]+)/mg;
        next if $db eq 'initgroups' && !@rules;
        return $reject->("unsupported or ambiguous NSS $db rule: ".join('; ', @rules))
            unless @rules == 1 && $rules[0] =~ /\A(?:files|compat)(?:\s+systemd)?\s*\z/;
        if ($rules[0] =~ /\Acompat\b/) {
            # Local compat is equivalent to files only with no NIS +/- entries.
            my @files = $db eq 'initgroups' ? qw(passwd group) : ($db);
            for my $file (@files) {
                my $raw = optional_read("/etc/$file");
                return $reject->("NSS compat $file cannot be proved local")
                    unless length($raw) && $raw !~ /^[ \t]*[+-]/m;
                my @extra = $nss =~ /^[ \t]*\Q${file}_compat\E[ \t]*:[ \t]*([^#\n]+)/mg;
                return $reject->("external NSS ${file}_compat rule")
                    if @extra && (@extra != 1 || $extra[0] !~ /\Afiles\s*\z/);
            }
        }
    }
    my ($iok, $effective_groups) = capture_status('timeout', '10', 'id', '-G', '--', $pw[0]);
    return $reject->('cannot verify effective group membership')
        unless $iok && $effective_groups =~ /\A\d+(?:[ \t]+\d+)*\s*\z/;
    return $reject->("$pw[0] is not a member of $gr[0]")
        unless $root_group_check || grep {$_ == $gid} split /\s+/, $effective_groups;
    my ($pok, $passwd) = capture_status('timeout', '10', 'getent', 'passwd');
    my ($gok, $groups) = capture_status('timeout', '10', 'getent', 'group');
    return $reject->('NSS account/group enumeration failed') unless $pok && $gok;
    my ($found_user, $found_group) = (0, 0);
    for my $line (split /\n/, $passwd) {
        my @f = split /:/, $line, -1;
        return $reject->('invalid passwd enumeration')
            unless @f == 7 && $f[2] =~ /\A\d+\z/ && $f[3] =~ /\A\d+\z/;
        $found_user++ if $f[0] eq $pw[0] && $f[2] == $uid;
        return $reject->("foreign primary group member $f[0] (UID $f[2])")
            if $f[3] == $gid && $f[2] != $uid && $f[2] != 0;
    }
    for my $line (split /\n/, $groups) {
        my @f = split /:/, $line, -1;
        return $reject->('invalid group enumeration') unless @f == 4 && $f[2] =~ /\A\d+\z/;
        next unless $f[2] == $gid;
        return $reject->('duplicate or ambiguous group name') unless $f[0] eq $gr[0];
        $found_group++;
        for my $member (grep {length} split /,/, $f[3]) {
            my @m = getpwnam($member);
            return $reject->("foreign or unresolved supplementary group member $member")
                unless @m && ($m[2] == $uid || $m[2] == 0);
        }
    }
    return $reject->('account/group enumeration incomplete or ambiguous')
        unless $found_user == 1 && $found_group == 1;
    my ($lok, $listing) = capture_status('ls', '-ldn', '--color=never', '--', $path);
    return $reject->('extended ACL or unverified access method on directory')
        unless $lok && $listing =~ /\Ad[rwxstST-]{9}(?: |\. )/;
    for my $pid (all_pids()) {
        my $status = optional_read("/proc/$pid/status");
        my ($uids) = $status =~ /^Uid:\s+([^\n]+)/m;
        my ($gids) = $status =~ /^Gid:\s+([^\n]+)/m;
        my ($supp) = $status =~ /^Groups:[ \t]*([^\n]*)/m;
        if (!defined($uids) || !defined($gids) || !defined($supp)) {
            next unless -d "/proc/$pid";
            return $reject->("cannot verify credentials of PID $pid");
        }
        next unless grep {$_ == $gid} split /\s+/, "$gids $supp";
        return $reject->("foreign process PID $pid retains group $gr[0]")
            if grep {$_ != 0 && $_ != $uid} split /\s+/, $uids;
    }
    return 1;
}

# SSSD may resolve identities which getent enumeration does not list. Never
# treat an incomplete directory-service enumeration as proof of group privacy.
# For a direct account HOME below protected root ancestors, an explicitly
# approved removal of group-write avoids relying on that proof. No automatic
# chmod, no ACL changes, and no changes in preview or noninteractive checks.
sub account_home_matches {
    my ($uid, $home) = @_;
    my @pw = getpwuid($uid);
    return 0 unless @pw && $pw[2] == $uid && $pw[7] eq $home;
    my @byname = getpwnam($pw[0]);
    return @byname && $byname[2] == $uid && $byname[7] eq $home;
}

sub home_group_write_candidate {
    my ($installation, $uid, $error) = @_;
    return undef unless defined($uid) && $uid > 0 && defined($error);
    my $home = dirname($installation);
    return undef unless $error =~ /\AERROR: unsafe transaction ancestor \Q$home\E \(unsupported or ambiguous NSS (?:passwd|group|initgroups) rule: [^\n]*\bsss\b[^\n]*\)\n?\z/;
    return undef unless account_home_matches($uid, $home);
    return undef unless (realpath($home)//'') eq $home;
    protected_ancestors(dirname($home));
    my @s = lstat($home);
    return undef unless @s && S_ISDIR($s[2]) && $s[4] == $uid && ($s[2]&0020)
        && !($s[2]&0002);
    return undef unless $s[0] == (stat(dirname($home)))[0];
    no_mounts($home);
    # Refuse ACLs, rather than silently changing their effective mask.
    my ($ok, $listing) = capture_status('ls', '-ldn', '--color=never', '--', $home);
    return undef unless $ok && $listing =~ /\Ad[rwxstST-]{9}(?: |\. )/;
    return {path=>$home, dev=>$s[0], ino=>$s[1], uid=>$s[4], gid=>$s[5], mode=>$s[2]&07777};
}

sub remove_home_group_write {
    my ($candidate) = @_;
    fail('HOME permission change requires root') unless $> == 0;
    my $home = $candidate->{path};
    fail('account HOME identity changed') unless account_home_matches($candidate->{uid}, $home)
        && (realpath($home)//'') eq $home;
    protected_ancestors(dirname($home));
    no_mounts($home);
    sysopen my $fh, $home, O_RDONLY|O_NOFOLLOW|O_DIRECTORY
        or fail("open account HOME: $!");
    my @st = stat($fh);
    my @path = lstat($home);
    fail('HOME identity or permissions changed') unless @st && @path && S_ISDIR($st[2])
        && $st[0] == $candidate->{dev} && $st[1] == $candidate->{ino}
        && $path[0] == $st[0] && $path[1] == $st[1]
        && $st[4] == $candidate->{uid} && $st[5] == $candidate->{gid}
        && ($st[2]&07777) == $candidate->{mode};
    my ($ok, $listing) = capture_status('ls', '-ldn', '--color=never', '--', $home);
    fail('HOME ACL or access method changed') unless $ok && $listing =~ /\Ad[rwxstST-]{9}(?: |\. )/;
    my $mode = $candidate->{mode} & ~0020;
    chmod($mode, $fh) == 1 or fail("remove HOME group-write: $!");
    @st = stat($fh); @path = lstat($home);
    fail('HOME permission verification failed') unless @st && @path
        && $st[0] == $path[0] && $st[1] == $path[1]
        && $st[4] == $candidate->{uid} && $st[5] == $candidate->{gid}
        && ($st[2]&07777) == $mode;
    $fh->sync or fail("sync HOME permissions: $!");
    close $fh or fail("close HOME: $!");
    return 1;
}

sub ui_check_home_layout {
    my ($installation, $uid) = @_;
    my $ok = eval {transaction_layout($installation, $uid); 1};
    return 1 if $ok;
    my $error = $@;
    my $c = home_group_write_candidate($installation, $uid, $error);
    die $error unless $c;
    print "\n  NSS includes SSSD; exclusive group membership cannot be proved.\n";
    printf "  HOME: %s\n  Current permissions: %04o\n  Required permissions: %04o\n",
        ui_safe($c->{path}), $c->{mode}, $c->{mode}&~0020;
    print "  Only group-write will be removed; ownership and NSS settings are unchanged.\n";
    print "  This permission change is permanent, even if the operation is cancelled later.\n";
    if (!LIVE_ENABLED) {
        print "  Preview: no permission changes made. Run LIVE to authorize the change.\n";
        die $error;
    }
    return 0 unless ui_yes('Remove group-write from the account HOME and continue?', 0);
    remove_home_group_write($c);
    ui_result(sprintf('[ OK ] Account HOME group-write removed: %s (%04o -> %04o)',
        ui_safe($c->{path}), $c->{mode}, $c->{mode}&~0020));
    transaction_layout($installation, $uid);
    return 1;
}

sub transaction_layout {
    my ($r, $uid) = @_;
    path_check($r);
    my $parent = dirname($r);
    fail('noncanonical parent') unless (realpath($parent)//'') eq $parent;
    my @chain;
    my $p = $parent;
    while (1) {
        unshift @chain, $p;
        last if $p eq '/';
        $p = dirname($p);
    }
    my ($anchor, $account);
    my $dev = (stat($parent))[0];
    for my $d (@chain) {
        my @st = lstat($d);
        fail("unsafe transaction ancestor $d")
            unless @st && S_ISDIR($st[2]) && !($st[2]&0002);
        if ($st[2]&0020) {
            my $reason = 'root-owned ancestor must not be group-writable';
            fail("unsafe transaction ancestor $d ($reason)")
                unless $st[4] != 0 && private_sysop_group($d, $st[4], $st[5], \$reason);
        }
        if (!defined($account) && $st[4] == 0) {
            $anchor = $d;
            next;
        }
        $account = $st[4] unless defined($account);
        fail("mixed/untrusted owners in installation ancestry: $d") unless $account>0
            && $st[4] == $account;
        fail('installation ancestry crosses filesystem') unless $st[0] == $dev;
    }
    fail('no protected same-filesystem transaction anchor') unless defined($anchor)
        && (stat($anchor))[0] == $dev;
    if (defined $account) {
        fail('installation owner differs from writable parent owner') if defined($uid)
            && $uid != $account;
        fail('home layout requires root supervisor') unless $> == 0 || $fs_child;
        return {anchor => $anchor, home => 1, uid => $account, work => File::Spec->catdir($anchor,
            '.dxs-updater-home-'.substr(sha256_hex($r), 0, 32))};
    }
    return {anchor => $parent, home => 0, work => File::Spec->catdir($parent,
        '.dxs-updater-'.basename($r))};
}

sub tree_work {
    return $home_fs && defined($work)?"$work/trees":$work;
}

# File operations under a user's writable parent execute in a child with all
# real/effective/saved/fs UIDs and GIDs changed permanently. The root parent
# retains only the durable lock/journal and the bounded service-control logic.
# The inherited lock remains held until the worker finishes, even if the
# supervisor is killed. Signals to the supervisor are deferred during a phase.

sub owner_file_call {
    my ($cb, $force_owner) = @_;
    return $cb->() unless !$fs_child && ($home_fs || ($force_owner && $owner));
    fail('owner filesystem worker requires root and non-root account') unless $> == 0
        && defined($owner)
        && defined($group) && $owner>0 && $group>0;
    my @pw = getpwuid($owner);
    fail('unknown filesystem account') unless @pw && $pw[2] == $owner;
    my $groups = capture('id', '-G', '--', $pw[0]);
    fail('invalid account group list') unless $groups =~ /\A\d+(?:[ \t]+\d+)*\s*\z/;
    my @gids = grep {length} split /\s+/, $groups;
    fail('account is not a member of the installation group') unless grep {$_ == $group} @gids;
    my $dw = tree_work();
    STDOUT->flush; STDERR->flush;
    pipe(my $rd, my $wr) or fail('filesystem worker pipe');
    my $pid = fork();
    fail('filesystem worker fork') unless defined $pid;
    if (!$pid) {
        close $rd;
        # Do not release the transaction lock in this child. It protects the
        # in-flight filesystem phase if the parent dies unexpectedly.
        my $result;
        my $ok = eval {
            $) = join(' ', $group, @gids);
            $( = $group;
            POSIX::setgid($group) == 0 or fail('filesystem worker setgid');
            POSIX::setuid($owner) == 0 or fail('filesystem worker setuid');
            my $status = read_file('/proc/self/status');
            fail('filesystem worker credentials not permanently dropped')
                unless $status =~ /^Uid:\s+$owner\s+$owner\s+$owner\s+$owner\s*$/m
                && $status =~ /^Gid:\s+$group\s+$group\s+$group\s+$group\s*$/m
                && $status =~ /^CapEff:\s+0+\s*$/m && $status =~ /^CapPrm:\s+0+\s*$/m;
            fail('filesystem worker UID/GID mismatch') unless $< == $owner && $> == $owner
                && 0+$( == $group && 0+$) == $group;
            $fs_child = 1;
            $home_fs = 0;
            $work = $dw;
            $ENV{HOME} = $pw[7]; $ENV{USER} = $ENV{LOGNAME} = $pw[0];
            delete @ENV{qw(TMPDIR TEMP TMP)};
            if (defined($work) && -d "$work/tmp-owner" && !-l "$work/tmp-owner") {
                $ENV{TMPDIR} = $ENV{TEMP} = $ENV{TMP} = "$work/tmp-owner";
            }
            chdir('/') or fail('filesystem worker cwd');
            $result = $cb->();
            1;
        };
        my $err = $@;
        my $msg = eval {$json->encode({ok => $ok?1:0, result => $result, error => $err})};
        $msg = $json->encode({ok => 0, error => 'filesystem worker could not encode result'})
            unless defined $msg;
        print {$wr} $msg;
        close $wr;
        STDOUT->flush; STDERR->flush;
        POSIX::_exit($ok?0:1);
    }
    close $wr;
    my $interrupted = 0;
    local $SIG{INT} = sub {$interrupted = 1};
    local $SIG{TERM} = sub {$interrupted = 1};
    my $raw = '';
    while (1) {
        my $n = read($rd, my $chunk, 65536);
        if (!defined($n)) {next if $!{EINTR}; last;}
        last unless $n;
        # Consume the complete pipe before waiting even if the child exceeded
        # the limit; never let a blocked worker outlive its transaction lock.
        $raw .= $chunk if length($raw) <= 16*1048576;
    }
    close $rd;
    while (waitpid($pid, 0)<0) {
        next if $!{EINTR};
        fail('filesystem worker wait failed');
    }
    my $rc = $?;
    fail('interrupted during filesystem phase; worker has exited') if $interrupted;
    fail('filesystem worker response too large') if length($raw)>16*1048576;
    my $v = eval {$json->decode($raw)};
    fail('filesystem worker terminated without valid result') unless ref($v) eq 'HASH';
    fail('owner filesystem phase: '.($v->{error}//'failed')) unless $rc == 0 && $v->{ok};
    my $result = $v->{result};
    utf8::downgrade($result, 1) if defined($result) && !ref($result);
    return $result;
}

# Fail before stopping services when a non-root copy cannot preserve metadata.
# This covers the owner/group layout produced by the Bash installer. Mixed
# ownership is not silently converted or copied with elevated privileges.
sub owner_tree_preflight {
    my ($tree) = @_;
    return 1 unless $home_fs || $fs_child;
    return owner_file_call(sub {owner_tree_preflight($tree)}) if $home_fs;
    my %groups = map {$_ => 1} split /\s+/, $);
    my $dev = (stat($tree))[0];
    my (%counts, @bad);
    my $total = 0;
    walk($tree, sub {
        my ($path, $st) = @_;
        ++$total;
        ++$counts{"$st->[4]:$st->[5]"};
        return if $st->[4] == $owner && $groups{$st->[5]};
        push @bad, {path => $path, uid => $st->[4], gid => $st->[5],
            mode => sprintf('%04o', $st->[2]&07777), links => $st->[3],
            kind => S_ISREG($st->[2])?'file':S_ISDIR($st->[2])?'directory':'symlink'};
    }, $dev);
    print "OWNERSHIP AUDIT entries=$total incompatible=", scalar(@bad), "\n";
    for my $key (sort keys %counts) {
        my ($uid, $gid) = split /:/, $key;
        my $user = getpwuid($uid)//$uid;
        my $group_name = getgrgid($gid)//$gid;
        print "  $user:$group_name ($key): $counts{$key}\n";
    }
    if (@bad) {
        ui_event("[WARNING] ".scalar(@bad)." incompatible ownership entries; full list in log.");
        for my $entry (@bad) {
            print '  INCOMPATIBLE ', $json->encode($entry), "\n";
        }
        print "Review affected files and correct only confirmed accidental ownership offline.\n";
        fail('file ownership cannot be preserved as SYSOP: '.scalar(@bad).
            ' incompatible entries; review full ownership audit in the operation log. '.
            'No ownership changed.');
    }
    return 1;
}

# Display observed identities without deriving runtime credentials from a HOME name.
sub identity_stat {
    my ($path, $directory) = @_;
    return undef unless defined($path) && length($path);
    my @st = lstat($path);
    return undef unless @st && ($directory ? S_ISDIR($st[2]) : S_ISREG($st[2]));
    return [0+$st[4], 0+$st[5]];
}

sub identity_unit {
    my ($v) = @_;
    # Account discovery is independent of lifecycle/stop policy.
    return undef unless $v && $v->{ok} && $v->{associated}
        && ($v->{LoadState}//'') eq 'loaded'
        && defined($v->{User}) && defined($v->{Group});
    my $u = $v->{User} || 'root';
    my @pw = $u =~ /\A\d+\z/ ? getpwuid($u) : getpwnam($u);
    return undef unless @pw;
    my $g = $v->{Group}//'';
    my @gr = !length($g) ? getgrgid($pw[3])
        : $g =~ /\A\d+\z/ ? getgrgid($g) : getgrnam($g);
    return undef unless @gr;
    return [0+$pw[2], 0+$gr[2]];
}

sub installation_identity {
    my ($path, $inventory, $blocks) = @_;
    ($inventory, $blocks) = service_inventory() unless $inventory;
    my $unit = $inventory->{spider};
    my %processes;
    if ($unit->{confirmed}) {
        my $p = proc_info($unit->{MainPID});
        $processes{$p->{pid}} = $p if $p && $p->{start} eq $unit->{pid_start};
    }
    for my $pid (all_pids()) {
        my $p = proc_info($pid) or next;
        next unless manual_tree_candidate($p, $path) || manual_cluster($p);
        $processes{$pid} = $p;
    }
    my @p = values %processes;
    my $process = @p == 1 ? [@{$p[0]}{qw(uid gid)}] : undef;
    my $manual = @p == 1 && !$unit->{confirmed}
        && manual_tree_candidate($p[0], $path);
    my $service = identity_unit($unit);
    my $file = identity_stat("$path/perl/cluster.pl", 0);
    my $tree = identity_stat($path, 1);
    # The service's primary group controls execution, NOT the filesystem
    # ownership policy. Preserve the existing installation's real owner and
    # group. Never derive an installation GID from User=/Group= in systemd.
    my $target = $file // $tree // $process // $service;

    my @account = $target ? getpwuid($target->[0]) : ();
    my $home = @account ? identity_stat($account[7], 1) : undef;
    my @errors;
    push @errors, 'Multiple DXSpider processes detected' if @p > 1;
    push @errors, 'Active service identity is not verified'
        if ($unit->{associated}//0) && ($unit->{ActiveState}//'') eq 'active' && !$unit->{confirmed};
    push @errors, 'Configured service account could not be resolved'
        if ($unit->{associated}//0) && ($unit->{ActiveState}//'') eq 'active' && !$service;
    push @errors, 'Installation account could not be resolved' unless $target && @account
        && defined(getgrgid($target->[1]));
    # The tree and cluster.pl should agree; do not silently select one if they
    # conflict. Runtime User must agree with installation User, but Group may
    # be the account's primary group rather than its supplementary tree group.
    push @errors, 'Installation directory differs from cluster.pl ownership; review before update'
        if $file && $tree && join(':', @$file) ne join(':', @$tree);
    for my $item (['Process', $process], ['Service', $service]) {
        next if $manual && $item->[0] eq 'Service' && unit_stopped($unit);
        push @errors, "$item->[0] user differs from installation owner; resolve identity before update"
            if $target && $item->[1] && $item->[1][0] != $target->[0];
    }
    if ($target && @account && $target->[1] != $account[3]) {
        my ($ok, $groups) = capture_status('timeout', '10', 'id', '-G', '--', $account[0]);
        push @errors, 'Installation owner supplementary group membership cannot be verified'
            unless $ok && $groups =~ /\A\d+(?:[ \t]+\d+)*\s*\z/
                && grep { $_ == $target->[1] } split /\s+/, $groups;
    }
    return {columns => [$process, $service, $file, $tree, $home],
        target => $target, home => @account ? $account[7] : '', errors => \@errors,
        unit => $unit->{associated} ? $unit->{name} : undef,
        unit_state => $unit->{ActiveState},
        startup => @p > 1 ? 'Ambiguous' : $manual ? 'Manual candidate'
            : $unit->{confirmed} ? 'systemd' : 'Not detected',
        pid => @p == 1 ? $p[0]{pid} : undef};
}

sub identity_table {
    my ($info) = @_;
    my @names = qw(Process Service cluster.pl Installation home);
    my (@users, @groups, @width);
    for my $i (0..$#names) {
        my $pair = $info->{columns}[$i];
        push @users, $pair ? ui_safe(scalar(getpwuid($pair->[0]))//$pair->[0]) : '-';
        push @groups, $pair ? ui_safe(scalar(getgrgid($pair->[1]))//$pair->[1]) : '-';
        push @width, max_of(12, max_of(length($names[$i]),
            max_of(length($users[$i]), length($groups[$i]))));
    }
    for my $row (['', @names], ['', map {'-' x $_} @width],
        ['Own', @users], ['Group', @groups]) {
        printf '%-8s  ', shift @$row;
        for my $i (0..$#$row) {
            printf '%-*s%s', $width[$i], $row->[$i], $i == $#$row ? "\n" : '    ';
        }
    }
}

sub ui_confirm_identity {
    my ($info) = @_;
    ui_section('INSTALLATION IDENTITY');
    print '  Installation: ', ui_safe($root), "\n";
    if (defined $info->{startup}) {
        print '  Startup: ', ui_safe($info->{startup});
        print ' (PID ', $info->{pid}, ')' if defined $info->{pid};
        print "\n";
    }
    if ($info->{unit}) {
        print '  Service: ', ui_safe($info->{unit});
        print ' (', ui_safe($info->{unit_state}), ')' if defined $info->{unit_state};
        print "\n";
    }
    print "  Manual restart requires separate launch and endpoint confirmation.\n"
        if ($info->{startup}//'') eq 'Manual candidate';
    print '  Account HOME: ', ui_safe($info->{home}), "\n\n";
    identity_table($info);
    print "\n  - = not detected or unavailable; HOME ownership is not installation ownership.\n";
    if (@{$info->{errors}}) {
        print '  BLOCK: ', ui_safe($_), "\n" for @{$info->{errors}};
        return 0;
    }
    my ($uid, $gid) = @{$info->{target}};
    print "\n  Proposed ownership: ", ui_safe(scalar(getpwuid($uid))//$uid), ':',
        ui_safe(scalar(getgrgid($gid))//$gid), "\n";
    my $confirmed = ui_yes('Is this information correct?', 1);
    return $confirmed unless $confirmed;
    # Runtime group can differ safely from the existing installation group.
    # Candidate normalization uses the *installation* owner/group shown above.
    return 1;
}

sub validate_root {
    my ($p, $missing, $approved, $operation) = @_;
    $operation //= '';
    path_check($p);
    my $parent = dirname($p);
    fail('noncanonical parent') unless (realpath($parent)//'') eq $parent;
    fail('unsafe executable inside installation') if under($script, $p);
    fail('installation symlink or noncanonical') if -l $p || (exists_path($p)
        && (realpath($p)//'') ne $p);
    fail('installation missing') if !$missing && !-d $p;
    my $restricted = replacement_boundary($p);
    if ($restricted && $operation ne 'backup' && $operation ne 'backup-recovery') {
        fail("installation cannot be atomically replaced: $p is a mount point or differs from parent filesystem $parent; BACKUP only");
    }
    ($owner, $group) = (undef, undef);

    if (-d $p) {
        fail('missing real cluster.pl') unless -f "$p/perl/cluster.pl" && !-l "$p/perl"
            && !-l "$p/perl/cluster.pl";
        my @s = stat("$p/perl/cluster.pl");
        ($owner, $group) = @s[4, 5];
    }
    # A normalized transaction may retain an original cluster.pl with a
    # different owner/group. Use its protected recorded account for recovery,
    # not the metadata of whichever tree happens to be active after a crash.
    my $layout = transaction_layout($p, undef);
    my $journal_path = "$layout->{work}/journal.json";
    my $saved;
    if ($> == 0 && exists_path($journal_path)) {
        protected_ancestors($layout->{work});
        $saved = protected_json($journal_path);
        fail('journal installation mismatch') unless ($saved->{root}//'') eq $p;
    }
    if ($restricted) {
        if ($operation eq 'backup-recovery') {
            require_interrupted_backup($saved, $p);
        } elsif ($saved && ($saved->{operation}//'') ne 'backup') {
            fail('mounted installation has a non-backup transaction; manual review required');
        }
    }
    if ($approved) {

        ($owner, $group) = @$approved;
        if ($saved && (!defined($saved->{owner}) || !defined($saved->{group})
                || $saved->{owner} != $owner || $saved->{group} != $group)) {
            # Never weaken recovery for a nonterminal or review-required journal.
            # A *completed* old transaction can be archived under its recorded
            # identity while holding the stable per-installation lock, before
            # acquiring the workspace with the new installation identity.
            fail('existing transaction uses a different account; resolve or archive it before changing ownership')
                unless defined($saved->{owner}) && defined($saved->{group})
                && ($saved->{state}//'') =~ /\A(?:STAGED|COMMITTED|ROLLED_BACK)\z/
                && ($saved->{reconciliation}{status}//'') ne 'REVIEW_REQUIRED';
        }
    } elsif ($saved && ($saved->{normalize_update} || $saved->{normalize_restore})) {
        fail('invalid normalized journal account') unless defined($saved->{owner})
            && defined($saved->{group}) && $saved->{owner} =~ /\A\d+\z/
            && $saved->{group} =~ /\A\d+\z/;
        ($owner, $group) = @$saved{qw(owner group)};
    }
    $layout = transaction_layout($p, $owner);
    $home_fs = $layout->{home};
    $home_anchor = $layout->{anchor};
    return $p;
}

sub mount_paths {
    my @paths;

    for my $line (split /\n/, read_file('/proc/self/mountinfo')) {
        my @a = split / /, $line;
        next unless @a>5;
        my $m = $a[4];
        $m =~ s/\\([0-7]{3})/chr(oct($1))/ge;
        push @paths, $m;

    }
    return @paths;
}
sub no_mounts {
    my ($p, $allow_root) = @_;
    for my $m (mount_paths()) {
        next if $allow_root && $m eq $p;
        fail("mount within installation: $m") if under($m, $p);
    }
}
sub replacement_boundary {
    my ($p) = @_;
    return 0 unless -d $p;
    my @source = stat($p);
    my @parent = stat(dirname($p));
    fail("cannot stat installation or parent: $p") unless @source && @parent;
    return 1 if $source[0] != $parent[0];
    return scalar grep {$_ eq $p} mount_paths();
}
sub require_interrupted_backup {
    my ($saved, $p) = @_;
    fail('mounted installation: only recovery of an interrupted BACKUP is supported')
        unless ref($saved) eq 'HASH' && ($saved->{operation}//'') eq 'backup'
        && ($saved->{root}//'') eq $p && ($saved->{state}//'') =~
            /\A(?:STOPPING|QUIESCENT|BACKING_UP|STARTING|VERIFIED|ROLLING_BACK|RECOVERY_REQUIRED)\z/
        && same($saved->{old_id},$saved->{new_id}) && same(ident($p),$saved->{old_id});
}

sub acquire {
    my ($create) = @_;
    my $layout = transaction_layout($root, $owner);
    $home_fs = $layout->{home};
    $home_anchor = $layout->{anchor};
    $work = $layout->{work};
    # Stable lock is deliberately outside the transaction that may be archived.
    my $lp = "$work.lock";
    sysopen($lock, $lp, O_RDWR|O_NOFOLLOW|($create?O_CREAT:0), 0600) or fail("lock: $!");
    my @l = stat($lock);
    fail('unsafe lock') unless @l && S_ISREG($l[2]) && $l[3] == 1 && $l[4] == $> && !($l[2]&0077);
    fail('another updater holds the lock') unless flock($lock, LOCK_EX|LOCK_NB);
    ensure_workspace($create);
}

sub ensure_workspace {
    my ($create) = @_;
    my $parent = $home_anchor//dirname($root);
    my @s = stat($parent);
    if (!exists_path($work)) {
        fail('no transaction workspace') unless $create;
        my $mode = $home_fs?0711:$fixture?0700:0711;
        mkdir($work, $mode) or fail("mkdir $work: $!");
        chmod($mode, $work) or fail('workspace mode');
        sync_dir($parent)
    }
    my @w = lstat($work);
    fail('unsafe workspace') unless @w && S_ISDIR($w[2]) && $w[4] == $> && !($w[2]&0066)
        && $w[0] == $s[0];
    if ($home_fs) {
        if (!defined($owner) || !defined($group)) {
            my $saved = protected_json("$work/journal.json");
            fail('missing active tree and mismatched workspace account')
                unless ($saved->{root}//'') eq $root
                && ($saved->{owner}//0) == transaction_layout($root, undef)->{uid}
                && ($saved->{group}//0)>0;
            ($owner, $group) = @$saved{qw(owner group)};
        }
        my $tree = "$work/trees";
        if (!exists_path($tree)) {
            fail('missing retained tree workspace') unless $create
                && !exists_path("$work/journal.json");
            mkdir($tree, 0700) or fail('create owner tree workspace');
            chown($owner, $group, $tree) == 1 or fail('assign owner tree workspace');
            sync_dir($work);
        }
        my @t = lstat($tree);
        fail('unsafe owner tree workspace') unless @t && S_ISDIR($t[2]) && $t[4] == $owner
            && $t[5] == $group && !($t[2]&0077) && $t[0] == $w[0];
    }
}

sub configure_tmp {
    if ($home_fs && !$fs_child) {
        my @args = @_;
        return owner_file_call(sub {configure_tmp(@args)});
    }
    for my $d ('tmp-root', 'tmp-owner') {
        my $p = "$work/$d";
        my $uid = $d eq 'tmp-owner' && defined($owner)?$owner:$>;
        my $gid = $d eq 'tmp-owner' && defined($group)?$group:(stat($work))[5];
        if (!exists_path($p)) {
            mkdir($p, 0700) or fail("mkdir $p");
            chown($uid, $gid, $p) == 1 or fail("chown $p")
        }
        my @s = lstat($p);
        fail("unsafe temporary directory $p") unless @s && S_ISDIR($s[2]) && $s[4] == $uid
            && !($s[2]&0077);
    }
    $ENV{TMPDIR} = $ENV{TEMP} = $ENV{TMP} = "$work/tmp-root";
}

# Branch names are data, never shell arguments or filesystem paths.
# Limit the accepted alphabet and length for portable logs and backup metadata.
# Reserve the two existing revision-status sentinels (unknown, detached).
sub valid_branch {
    my ($b) = @_;
    return 0 unless defined($b) && !ref($b) && length($b) <= 200
        && $b =~ m{\A[A-Za-z0-9_][A-Za-z0-9._+/-]*\z};
    return 0 if $b =~ m{(?:\.\.|//|/\.|/\z|\.\z)}
        || $b =~ m{(?:\.lock)(?:/|\z)}
        || $b =~ /\A(?:HEAD|unknown|detached)\z/;
    return 1;
}

sub standard_branch {
    my ($b) = @_;
    return valid_branch($b) && ($b eq 'mojo' || $b eq 'test');
}

sub load_journal {
    fail('missing journal') unless -f "$work/journal.json" && !-l "$work/journal.json";
    $j = $json->decode(read_file("$work/journal.json"));
    fail('journal mismatch') unless $j->{version} == 1 && $j->{root} eq $root
        && $j->{fixture} == ($fixture?1:0) && ($j->{systemd_fixture}//0) == ($systemd_fixture?1:0)
        && valid_branch($j->{branch});
    fail('journal layout/account mismatch') if ($j->{home_layout}//0) != ($home_fs?1:0) || ($home_fs
        && (($j->{owner}//0) != $owner || ($j->{group}//0) != $group));
}

# ==========================================================================
# 02. Filesystem inventory and capacity planning
# ==========================================================================

sub walk {
    my ($p, $cb, $dev, $estimate, $prune) = @_;
    my @s = lstat($p);
    if (!@s) {
        if ($estimate && $! == ENOENT) {
            $$estimate++;
            return
        }
        fail("lstat $p: $!")
    }
    fail("different filesystem: $p") if $s[0] != $dev;
    fail("special file: $p") unless S_ISDIR($s[2]) || S_ISREG($s[2]) || S_ISLNK($s[2]);
    $cb->($p, \@s);
    if (S_ISDIR($s[2]) && !($prune && $prune->($p))) {
        if (!opendir(my $dh, $p)) {
            if ($estimate && $! == ENOENT) {
                $$estimate++;
                return
            }
            fail("opendir $p: $!")
        } else {
            my @n = sort grep {$_ ne '.' && $_ ne '..'} readdir $dh;
            closedir $dh;
            walk("$p/$_", $cb, $dev, $estimate, $prune) for @n
        }
    }
}

# Estimate a real copy, not the size of an already existing rollback tree.
# Count hardlinks once per copy set; round regular files conservatively and
# use the larger of allocated and apparent size (also safe for sparse files).

sub entry_bytes {
    my ($s) = @_;
    my $allocated = $s->[12]*512;
    my $apparent = S_ISREG($s->[2])?int(($s->[7]+4095)/4096)*4096:0;
    my $data = $allocated>$apparent?$allocated:$apparent;
    return $data+4096; # filesystem metadata allowance per inode
}

sub inventory_sizes {
    if ($home_fs && !$fs_child) {
        my @args = @_;
        return owner_file_call(sub {inventory_sizes(@args)});
    }
    my ($r, $strict, $detect_db, @parts) = @_;
    my $prune = ref($parts[0]) eq 'CODE'?shift(@parts):undef;
    my ($b, $n, $vanished) = (0, 0, 0);
    my $dev = (stat($r))[0];
    my (%seen, %files, @db);
    for my $p (@parts) {
        walk("$r/$p", sub{
            my ($path, $s) = @_;
            my $k = "$s->[0]:$s->[1]";
            if (!$seen{$k}++) {
                ++$n;
                $b += entry_bytes($s)
            }
            return unless $detect_db && S_ISREG($s->[2]);
            $files{$path} = entry_bytes($s);
            return unless $s->[7] >= 16;
            if (!sysopen(my $fh, $path, O_RDONLY|O_NOFOLLOW)) {
                if (!$strict && $! == ENOENT) {
                    ++$vanished;
                    return
                }
                fail("open SQLite signature $path: $!")
            }
            else {
                binmode $fh;
                my $nread = read($fh, my $header, 16);
                fail("read $path: $!") unless defined $nread;
                close $fh or fail("close $path: $!");
                push @db, $path if $nread == 16 && $header eq "SQLite format 3\0";
            }
        }, $dev, $strict?undef:\$vanished, $prune)
    }
    print "CAPACITY observation: $vanished transient entries disappeared; estimate only\n" if $vanished;
    my ($scratch, $sn) = (0, 0);
    for my $db (@db) {
        my ($dbb, $dbn) = (8192, 2);
        for my $suffix ('', '-wal', '-shm', '-journal') {
            my $p = "$db$suffix";
            next unless exists $files{$p};
            $dbb += $files{$p};
            ++$dbn
        }
        $scratch = $dbb if $dbb>$scratch;
        $sn = $dbn if $dbn>$sn;
    }
    return {bytes => $b, inodes => $n, sqlite_bytes => $scratch, sqlite_inodes => $sn, dbs => \@db};
}

# The backup retains the directory entries and metadata but never their contents.
# The candidate and rollback manifests use the full, unfiltered tree.

sub mounted_lost_found {
    my ($r)=@_;
    my @matches;
    for my $line (split /\n/,read_file('/proc/self/mountinfo')) {
        my ($left,$right)=split / - /,$line,2;
        next unless defined $right;
        my @a=split / /,$left; my ($type)=split / /,$right;
        next unless @a>=6;
        my $mount=$a[4]; $mount=~s/\\([0-7]{3})/chr(oct($1))/ge;
        push @matches,[$a[3],$type] if $mount eq $r;
    }
    # Do not treat bind-mounted subdirectories, non-ext filesystems, or
    # ambiguous stacked mounts as an ext filesystem root.
    return 0 unless @matches==1 && $matches[0][0] eq '/'
        && $matches[0][1] =~ /\Aext[234]\z/;

    my @st=lstat("$r/lost+found");
    return 0 unless @st && S_ISDIR($st[2]) && $st[4]==0 && $st[5]==0
        && ($st[2]&07777)==0700 && $st[0]==(stat($r))[0];
    return 1;
}
sub backup_reserved {
    my ($r)=@_;
    return () unless defined($root) && $r eq $root;
    return mounted_lost_found($r)?('lost+found'):();
}
sub backup_prune {
    my ($r) = @_;
    my %skip = map {("$r/./$_", 1)} (@backup_empty, backup_reserved($r));
    return sub {
        exists $skip{$_[0]}
    };
}

sub backup_sizes {
    my ($r, $strict) = @_;
    return inventory_sizes($r, $strict, 0, backup_prune($r), '.')
}

sub backup_filters {
    return map {"--exclude=/$_/*"} @backup_empty
}

sub nonpersistent_parts {
    my ($r) = @_;
    opendir my $dh, $r or fail("open $r: $!");
    my %exclude = map {$_ => 1} ('.', '..', @persistent);
    my @p = sort grep {!$exclude{$_}} readdir $dh;
    closedir $dh;
    return @p;
}

sub max_of {
    return $_[0]>$_[1]?$_[0]:$_[1]
}

sub capacity_margin {
    my ($b, $n) = @_;
    return(max_of(max_of(64*1048576,
        int(($b+19)/20)),$reserve*1073741824),max_of(128,int(($n+19)/20)));
}

sub available_capacity {
    my ($path) = @_;
    $path //= dirname($root);
    my @d = split /\s+/, (split /\n/, capture('df', '-PB1', $path))[-1];
    my @i = split /\s+/, (split /\n/, capture('df', '-Pi', $path))[-1];
    fail('df result invalid') unless ($d[3]//'') =~ /^\d+$/ && ($i[1]//'') =~ /^\d+$/ && ($i[3]//'') =~ /^\d+$/;
    # Btrfs has no fixed inode pool. Only accept this sentinel when both
    # df and stat independently report zero totals/free on Btrfs.
    if ($i[1] == 0 && $i[3] == 0) {
        my $fs = capture('stat', '-f', '-c', '%T %c %d', '--', $path);
        return (0+$d[3], undef) if $fs =~ /\Abtrfs 0 0\s*\z/;
    }
    return (0+$d[3], 0+$i[3]);
}

sub capacity_fits {
    my ($free, $free_n, $need, $in) = @_;
    return $free >= $need && (!defined($free_n) || $free_n >= $in);
}

sub capacity_check {
    my ($need, $in, $strict, $path) = @_;
    my ($free, $free_n) = available_capacity($path);
    print "CAPACITY bytes=$free required=$need inodes=", ($free_n // 'dynamic-btrfs'),
        " required=$in strict=", ($strict?1:0), "\n";
    fail('insufficient bytes or inodes') unless capacity_fits($free,$free_n,$need,$in);
}

sub capacity {
    if ($home_fs && !$fs_child) {
        my @args = @_;
        return @{owner_file_call(sub {[capacity(@args)]})};
    }
    my ($download, $strict, $report_only) = @_;
    my $restoring = (!$download && $j && ($j->{operation}//'') eq 'restore' && defined($work)
        && -d "$work/candidate");
    my $p = inventory_sizes($restoring?"$work/candidate":$root, $strict, 1, @persistent);
    if ($restoring) { $p->{bytes} = 0; $p->{inodes} = 0; } # already copied historical data
    my ($gb, $gn, $bb, $bn) = (0, 0, 0, 0);
    my ($backup_upper,$backup_deferred,$backup_measured)=(0,0,0);
    if ($download) {
        my $g = inventory_sizes($root, $strict, 0, nonpersistent_parts($root));
        # Before download only: existing code and Git, not runtime data. Factor
        # two and a 32 MiB floor allow growth; this is not a remote download quota.
        ($gb, $gn) = (max_of(32*1048576, 2*$g->{bytes}), max_of(256, 2*$g->{inodes}));
    }
    if ($backup) {
        sysop_backup_base() unless $fixture;
        my $b = backup_sizes($root, $strict);
        ($bb, $bn) = @$b{qw(bytes inodes)};
        unless($fixture) {
            zip_require(); $bn=2; $backup_upper=$bb;
            my ($free,$free_n)=available_capacity();
            my $upper_total=$gb+$p->{bytes}+max_of($p->{sqlite_bytes},$bb);
            my $upper_i=$gn+$p->{inodes}+max_of($p->{sqlite_inodes},$bn);
            my ($um,$un)=capacity_margin($upper_total,$upper_i);
            unless(capacity_fits($free,$free_n,$upper_total+$um,$upper_i+$un)) {
                if($strict) {
                    my $z=zip_measure_source($root); $bb=zip_compressed_budget($z->{compressed});
                    $backup_measured=1;
                    print "CAPACITY compressed backup measured: $bb bytes including format allowance\n";
                } else {
                    # Only preparation is authorized by this estimate. Exact
                    # compressed bytes are checked after writers stop, before
                    # activation and before publishing a ZIP.
                    $bb=1048576; $backup_deferred=1;
                    print "CAPACITY backup compressed size deferred to quiescence\n";
                }
            }
        }
    }
    # Scratch copies are checked and removed one by one BEFORE optional backup.
    # Peak extra space is the maximum of those phases, not their sum.
    my $subtotal = $gb+$p->{bytes}+max_of($p->{sqlite_bytes}, $bb);
    my $subn = $gn+$p->{inodes}+max_of($p->{sqlite_inodes}, $bn);
    my ($margin, $mn) = capacity_margin($subtotal, $subn);
    my $need = $subtotal+$margin;
    my $in = $subn+$mn;
    print "CAPACITY DETAIL git_estimate=$gb persistence=$p->{bytes} sqlite_peak=$p->{sqlite_bytes} backup=$bb rollback_rename=0 margin=$margin databases=", scalar(@{$p->{dbs}}), "\n";
    print "CAPACITY INODES git_estimate=$gn persistence=$p->{inodes} sqlite_peak=$p->{sqlite_inodes} backup=$bn margin=$mn\n";
    unless ($report_only) {
        capacity_check($need, $in, $strict);
        inject('space')
    }
    return($need, $in, {git => $gb, persist => $p->{bytes}, sqlite => $p->{sqlite_bytes},
        backup => $bb, backup_upper=>$backup_upper, backup_deferred=>$backup_deferred,
        backup_measured=>$backup_measured, margin => $margin});
}

# ==========================================================================
# 03. Git sources, integrity and version metadata
# ==========================================================================

sub as_owner {
    my @cmd = @_;
    return @cmd if ($fixture && !$home_fs) || !defined($owner)
        || ($owner == $> && (!defined($group) || $group == 0+$)));
    fail('cannot switch to installation owner') unless $> == 0;
    my $u = getpwuid($owner);
    my $g = getgrgid($group);
    fail('unknown installation owner/group') unless defined($u) && defined($g);
    my $tw = tree_work();
    my @tmp = defined($tw) && -d "$tw/tmp-owner"?('env', "TMPDIR=$tw/tmp-owner",
        "TMP=$tw/tmp-owner",
        "TEMP=$tw/tmp-owner"):();
    return ('runuser', '-u', $u, '-g', $g, '--', @tmp, @cmd);
}

sub git {
    my ($r, @args) = @_;
    return ('timeout', '180', as_owner('git', '-c', 'core.fsmonitor=false', '-c',
        'core.hooksPath=/dev/null', '-C', $r, @args))
}

sub git_value {
    my ($r, @args) = @_;
    my $s = capture(git($r, @args));
    chomp $s;
    return $s
}
# The exact malformed historical tag objects observed on Dirk's server on
# 2026-11-24. Never suppress an fsck diagnostic or modify any live repository.
sub legacy_tag_known {
    my ($id) = @_;
    my %known=map {$_=>1} qw(
  04e6dff018dcda66ddab7a87156f291bb23d1517
  15c8b9c8860d059a10facb0e26e4794041a7b41c
  1c62a66d708ae816f65f1c6b4a9ae26121fbf1e6
  23821fa6021dfa84d894e13cb36ac20ebc69ccbc
  241937815f94927b97f40a145c4457b529a8011a
  2b06ba2a27bc1bdc8654c3fc35224b9b6e07b0db
  32c509c5ba096b9c42e75a6f462067659b263fa8
  347b41a6de489a3a6e813ebd41534b05fc352019
  3a90d72e8dd56864b9547e5984c2aae1435da2c7
  3c196f20def468017ed8e7d7958133be08fc217b
  3d876ee439955408542d90b45ce6d0169ef261af
  3e905225447b5c9368993ff6ca9ffc0a2ea447cd
  3e97ca1ee1386bf082ffd0dafafdc8f7281071ee
  3eda8af506226b76dc2c516a5ab955c838b0cf6c
  49b58d78173f71f0cf2662d7ed853a46c994b197
  4b94745bd5d5376500c75c92ad61e5b4367685fa
  4c59d1c82c05dd8dd36fcf5a6c9375f91fafa69d
  4e023b306b2e9a600c445c030027c1c729c601f4
  51da7006b6a235d96963cb4395d1f12f17424d7e
  5c9b13eb6845c70f3df66ccc8e726220c83b3074
  5cfa31743b1c94671a59c5e05a0b44cfc5798a23
  5f5a5406ad4fd897e4dea2b350dfe89638bcd988
  61a638116636f57f1f9aa4aefce0ab67f481f8bd
  63536f03c5f16716edae155441f5210429b82ed2
  68a71e7d4cb7bdb19162413094333fb8a0b09bfa
  72e52902ea17eaaae6ee995eda72ead749badc79
  787c35a0152f973a2e8baf08fd8f0ecd4ea2b90a
  7e6194828cc5bd953e47e518aad1534b53b5fac7
  800a992226041d9cb643997784abeaa49f7002b9
  8171e6fc724e776db91117e7456447fb48be3209
  81b7ced6412a617dbe80a2817ddba80c048c4935
  82a069702aa7b9e345886974fe4481de05beff03
  858326cf472f6e94a55630b24f7fb0a2bc901643
  8a54f3d379a42a7a233cb9d0da6a17bc7f637bbf
  94ada69b423b3fbb6f2ab58b323fc45544209b38
  9844964fc5b5eb94c9633f57ce9a32262e1cd437
  9b90badf1f483d234fae5c4cc98c2b82cafe0d5d
  9d2de4abba1085fd8f5e2d89d96d6f6af7d1b3b9
  a48cd40af696e44023a2f7a797f1e90e809b88a0
  ae9483efc49c871915c77f61aa2d44f69a0d7a01
  b0b2162e805383c601ab2a1c21d94143244fd3af
  b1ee33d8e6d949785f4b8f459c924bb16ebc0bc8
  b228f13e37f7396da3d048f8d5234cb0b9b05f5c
  bc6fc0966a8b720f71928507656768d24ddfef9f
  c2eb9f292a487c2bb4f05c466023886af1b20294
  c57cca0b4d7e0bfe67d6e4d024af9d8d4faed458
  c6e950b85b66a57a72cddd9340cb4ce9cbac4e64
  c846667614942b33a490321ca90cfcad63bfb882
  d113228944cb418f7ec90f77446691f72753bf1f
  d84e2b9c2fbed1a5f02a5a5de5db7afa34366deb
  dc81979d9c2ac5ffa3f627bf3c82ee615817158a
  dee6eca36270fb7710f7a7ac9f15c5c1ce2cf0a8
  dfbc130ea762b544af94310c7c317a8be094d992
  e455a79f977d41f15294bc991748fa897d93ef1e
  ea9a9c0524348e671ccfe1d4a6f012efbce2b98f
  ecdb343cb20c9305165fbdbc447e78f54ae94413
  f715304bd13d36b5c7240ffb2b1ff2249fbbfd1c
  f991742b43b4c5a309b2ddf8d52328582d18afc9
 );
    return $known{$id};
}

sub fsck_report {
    my ($r) = @_;
    my @cmd = git($r, 'fsck', '--full', '--no-dangling', '--no-progress');
    my $pid = open(my $fh, '-|');
    fail('fsck fork failed') unless defined $pid;
    if (!$pid) {
        open STDERR, '>&', STDOUT or POSIX::_exit(126);
        exec {$cmd[0]} @cmd or POSIX::_exit(127)
    }
    binmode $fh;
    my $out = do{
        local $/;
        <$fh>//''
    };
    close $fh;
    my $status = $?;
    print $out if length $out;
    return($status, $out);
}

# Git versions without --no-object-names still support the ordinary
# rev-list --objects format. Only its leading object ID is significant.
sub git_reachable_objects {
    my ($r) = @_;
    my @cmd = git($r, 'rev-list', '--objects', '--all', '--reflog', '--indexed-objects');
    my ($ok, $raw) = capture_status(@cmd);
    fail('Git reachable-object enumeration failed (rev-list --objects --all --reflog --indexed-objects)') unless $ok;
    my %ids;
    for my $line (split /\n/, $raw) {
        fail('unexpected Git reachable-object output') unless $line =~ /\A([0-9a-f]{40})(?: |\z)/;
        $ids{$1} = 1;
    }
    fail('Git reachable-object enumeration is empty') unless keys %ids;
    return \%ids;
}

sub repair_legacy_tags {
    my ($r, $url) = @_;
    my ($status, $out) = fsck_report($r);
    return undef if $status == 0;
    fail('Git fsck failed; no historical tag repair for this source') unless $url eq $remote[0];
    # fsck's object/pack error bits vary with loose vs packed objects. Never
    # accept a timeout, a signal, a missing-object bit or another diagnostic.
    fail('Git fsck failed with unexpected status') unless $status == 256 || $status == 1024
        || $status == 1280;
    my %bad;
    for my $line(split /\n/, $out) {
        fail('Git fsck has an unapproved diagnostic')
            unless $line =~  /\Aerror in tag ([0-9a-f]{40}): missingSpaceBeforeDate: invalid author\/committer line - missing space before date\z/;
        my $id = $1;
        fail('Git fsck has an unknown historical tag') unless legacy_tag_known($id);
        $bad{$id} = 1;
    }
    fail('Git fsck failure without recognized diagnostics') unless keys %bad;
    my %reachable = %{git_reachable_objects($r)};
    for my $id (sort keys %bad) {
        fail('malformed tag is reachable; cannot repair') if $reachable{$id};
        fail('malformed object is not a tag') unless git_value($r, 'cat-file', '-t', $id) eq 'tag'
    }

    # Only stage_git calls this on a fresh disposable clone, never on source,
    # active tree, recovery tree, or an accepted candidate. A normal repack and
    # prune removes unreferenced objects; all reachable objects are retained.
    # Check temporary pack capacity before writing. Full integrity is mandatory
    # afterwards, with the default severity of every fsck diagnostic unchanged.

    my $sz = inventory_sizes($r, 1, 0, '.git');
    my ($mb, $mn) = capacity_margin(2*$sz->{bytes}, $sz->{inodes});
    capacity_check(2*$sz->{bytes}+$mb, $sz->{inodes}+$mn, 1);
    print 'GIT LEGACY TAG CLEANUP: ', scalar(keys %bad),
        " unreachable known tags; fresh clone only\n";
    run(git($r, '-c', 'gc.auto=0', 'repack', '-a', '-d'));
    run(git($r, 'prune', '--expire=now'));
    my ($after) = fsck_report($r);
    fail('Git fsck still fails after isolated cleanup') if $after;
    # Recheck that every previously reachable object still exists in the same
    # reachable set, in addition to the strict integrity and checkout checks.
    my %now = %{git_reachable_objects($r)};
    fail('reachable Git objects changed during cleanup') unless keys(%now) == keys(%reachable)
        && !grep {!$now{$_}} keys %reachable;
    for my $id(keys %bad) {
        my ($ok) = capture_status(git($r, 'cat-file', '-e', $id));
        fail('historical tag was not removed') if $ok
    }
    print "GIT LEGACY TAG CLEANUP PASS; full fsck clean\n";
    return {objects => [sort keys %bad],
        policy => 'fresh clone only; unreachable historical tags; full fsck clean'};
}
# DXSpider cluster.pl derives version/build from an annotated Git tag.
# --no-tags is useful for rejecting legacy objects, but a tagless checkout
# is not a runnable revision of that code. Never manufacture a version tag.
sub needs_version_tags {
    my ($r) = @_;
    return -f "$r/perl/cluster.pl"
        && read_file("$r/perl/cluster.pl") =~  /\bgit\s+--git-dir=\$root\/\.git\s+describe\s+--long\b/;
}

# Version metadata is optional when cluster.pl does not use Git version tags.
# Compare absence explicitly; never serialize a top-level undef or scalar.
sub version_metadata_equal {
    my ($actual,$expected)=@_;
    return 1 if !defined($actual) && !defined($expected);
    return 0 unless ref($actual) eq 'HASH' && ref($expected) eq 'HASH';
    return $json->encode($actual) eq $json->encode($expected);
}
sub version_identity {
    if ($home_fs && !$fs_child) {
        my @args = @_;
        return owner_file_call(sub {version_identity(@args)});
    }
    my ($r) = @_;
    return undef unless needs_version_tags($r);
    my ($ok, $desc) = capture_status(git($r, 'describe', '--long'));
    chomp $desc;
    fail('DXSpider requires a valid annotated numeric Git version tag') unless $ok
        && $desc =~  /\A\d+(?:\.\d+)*-\d+-g([0-9a-f]+)\z/;
    my $abbrev = $1;
    fail('Git describe does not identify HEAD') unless index(git_value($r, 'rev-parse', 'HEAD'),
        $abbrev) == 0;
    return {describe => $desc, refs_sha => sha256_hex(capture(git($r, 'for-each-ref',
        '--format=%(refname) %(objectname)', 'refs/tags')))};
}

sub version_tag_refs {
    if ($home_fs && !$fs_child) {
        my @args = @_;
        return @{owner_file_call(sub {[version_tag_refs(@args)]})};
    }
    my ($url) = @_;
    my $out = capture('timeout', '90', as_owner('git', 'ls-remote', '--tags', '--', $url));
    my (%ref, %peeled);
    for my $line(split /\n/, $out) {
        fail('invalid remote tag advertisement')
            unless $line =~  /\A([0-9a-f]{40,64})\t(refs\/tags\/.+?)(\^\{\})?\z/;
        my ($id, $name, $p) = ($1, $2, $3);
        my $h = $p?\%peeled:\%ref;
        fail('duplicate remote tag advertisement') if exists $h->{$name};
        $h->{$name} = $id;
    }
    fail('orphan peeled tag advertisement') if grep {!exists $ref{$_}} keys %peeled;
    return(\%ref, \%peeled);
}

sub import_version_tags {
    my ($r, $url, $advisory) = @_;
    return undef unless needs_version_tags($r);
    my ($refs, $peeled) = version_tag_refs($url);
    my (@fetch, @excluded);
    my %ancestors = map {$_ => 1} split /\n/, capture(git($r, 'rev-list', 'HEAD'));

    # Only annotated tags that point into the selected branch history matter to
    # git describe. Lightweight tags are not used by its default invocation.
    # The exact already-audited malformed tag objects are not imported; no refs
    # or objects on the upstream repository are ever changed.

    for my $name(sort keys %$peeled) {
        my $id = $refs->{$name};
        my $target = $peeled->{$name};
        next unless $ancestors{$target};
        if (legacy_tag_known($id)) {
            fail('known malformed historical tag advertised by non-primary source')
                unless $url eq $remote[0];
            print "GIT VERSION TAG EXCLUDED known malformed object $id $name\n";
            push @excluded, $name;
            next
        }
        run(git($r, 'check-ref-format', $name));
        push @fetch, $name;
    }
    fail('no valid annotated version tag advertised on branch history') unless @fetch;
    my @pending = @fetch;
    while (@pending) {
        my @batch = splice(@pending, 0, 32);
        run(git($r, 'fetch', '--no-tags', '--', $url, map {"$_:$_"} @batch));
    }
    for my $name(@fetch) {
        fail('version tag changed during fetch') unless git_value($r, 'rev-parse',
            $name) eq $refs->{$name} && git_value($r, 'cat-file', '-t', $name) eq 'tag'
            && git_value($r,
            'rev-parse', "$name^{}") eq $peeled->{$name};
    }
    my ($after, $after_peeled) = version_tag_refs($url);
    fail('remote annotated tag advertisement changed during import') unless $json->encode([$refs,
        $peeled]) eq $json->encode([$after, $after_peeled]);
    my $v = version_identity($r);
    # Do not silently use an older valid tag if an omitted malformed tag could
    # provide the same or a closer version description. Fall back or block.
    my ($distance) = $v->{describe} =~  /-(\d+)-g[0-9a-f]+\z/;
    for my $name(@excluded) {
        my $d = git_value($r, 'rev-list', '--count', "$peeled->{$name}..HEAD");
        fail('excluded malformed tag could affect DXSpider build; refusing inferred version')
            unless $d =~ /\A\d+\z/ && $d>$distance;
    }
    $j->{git_version_remote_sha} = sha256_hex($json->encode([$refs, $peeled])) if !$advisory && ref($j) eq 'HASH';
    print "GIT VERSION PASS $v->{describe}; ", scalar(@fetch), " annotated tags imported\n";
    return $v;
}

sub clean_git {
    my ($r, $head, $br, $url, $fresh) = @_;
    fail('unsafe git directory') unless -d "$r/.git" && !-l "$r/.git";
    fail('wrong checkout root') unless git_value($r, 'rev-parse', '--show-toplevel') eq $r;
    fail('wrong HEAD/branch') unless git_value($r, 'rev-parse', 'HEAD') eq $head && git_value($r,
        'symbolic-ref', 'HEAD') eq "refs/heads/$br";
    fail('wrong remote provenance') unless git_value($r, 'config', '--get',
        'remote.origin.url') eq $url
        && git_value($r, 'rev-parse', "refs/remotes/origin/$br") eq $head;
    fail('external Git object store') if exists_path("$r/.git/objects/info/alternates");
    fail('dirty candidate') unless capture(git($r, 'status', '--porcelain=v1', '-z',
        '--untracked-files=all', '--ignored=matching')) eq '';
    return repair_legacy_tags($r, $url) if $fresh && $url eq $remote[0];
    run(git($r, 'fsck', '--full', '--no-dangling'));
    return undef;
}
# Git 2.17 status cannot disable rename detection. Decode porcelain v1 -z
# pairs (destination then source) before applying persistence exclusions.
# Emit separate records for the two changed paths of a rename. A copy does
# not itself modify its source. Keep all other records verbatim.
sub git_status_records {
    my ($s)=@_;
    return '' unless length($s);
    fail('unterminated porcelain status') unless substr($s,-1) eq "\0";
    my @in=split /\0/, $s, -1;
    pop @in;
    my @out;
    my $add=sub {
        my ($xy,$path)=@_;
        fail('invalid porcelain path') unless defined($path) && length($path);
        return if grep {under($path,$_) || $path eq "$_/"} @persistent;
        push @out,"$xy $path";
    };
    for (my $i=0;$i<@in;++$i) {
        my $rec=$in[$i];
        fail('invalid porcelain status') unless $rec =~ /\A([ MADRCUT?!])([ MADRCUT?!]) (.+)\z/s;
        my ($x,$y,$dst)=($1,$2,$3);
        if ($x =~ /[RC]/ || $y =~ /[RC]/) {
            fail('ambiguous porcelain rename/copy') if $x =~ /[RC]/ && $y =~ /[RC]/;
            fail('missing porcelain source path') unless ++$i<@in && length($in[$i]);
            my $from=$in[$i];
            if ($x =~ /[RC]/) {
                $add->('D ',$from) if $x eq 'R';
                $add->('A'.$y,$dst);
            } else {
                $add->($x.($y eq 'R'?'D':' '),$from) if $y eq 'R' || $x ne ' ';
                $add->(' A',$dst);
            }
        } else {
            $add->($x.$y,$dst);
        }
    }
    return @out ? join("\0",@out)."\0" : '';
}
sub local_changes {
    if ($home_fs && !$fs_child) {
        my @args = @_;
        return owner_file_call(sub {local_changes(@args)});
    }
    my ($r) = @_;
    return 'NO_GIT' unless -d "$r/.git" && !-l "$r/.git";
    my $s = capture(git($r, 'status', '--porcelain=v1', '-z',
        '--untracked-files=all', '--ignored=matching'));
    return git_status_records($s);
}

sub git_status_preflight {
    my ($candidate)=@_;
    my $delta=local_changes($candidate);
    fail('Git status preflight: nonpersistent candidate changes or unavailable Git') if length($delta);
    print "GIT STATUS PREFLIGHT PASS (production porcelain parser)\n";
    return 1;
}
sub installed_git_changes {
    my ($tree) = @_;
    my $changes = eval { local_changes($tree) };
    if (!defined($changes) || $@) {
        print "WARNING: installed Git status unavailable; save required local files before commit.\n";
        return 'UNREADABLE_GIT';
    }
    return $changes;
}

sub local_fingerprint {
    if ($home_fs && !$fs_child) {
        my @args = @_;
        return owner_file_call(sub {local_fingerprint(@args)});
    }
    my ($r, $dirty) = @_;
    my $head = $dirty =~ /\A(?:NO_GIT|UNREADABLE_GIT)\z/ ? $dirty :
        eval { git_value($r, 'rev-parse', 'HEAD') } // 'UNREADABLE_GIT';
    # A porcelain status alone cannot detect a second edit to the same file.
    # Hash the actual nonpersistent tree, not just the list of paths, when dirty.
    my $content = '';
    if (length $dirty) {
        opendir my $dh, $r or fail('open original root');
        my %exclude = map {$_ => 1} ('.', '..', '.git', @persistent);
        my @parts = sort grep {!$exclude{$_}} readdir $dh;
        closedir $dh;
        $content = manifest($r, @parts) if @parts;
    }
    return sha256_hex(join("\0", $head, $dirty, $content));
}

sub remote_head {
    if ($home_fs && !$fs_child) {
        my @args = @_;
        return owner_file_call(sub {remote_head(@args)});
    }
    my ($url, $br) = @_;
    fail('invalid branch') unless valid_branch($br);
    my ($ok, $s) = capture_status('timeout', '90', as_owner('git', 'ls-remote', '--heads',
        '--exit-code', '--', $url, "refs/heads/$br"));
    return undef unless $ok;
    # ls-remote patterns can also match suffixes of other refs. Accept only
    # the exact branch (not a tag, wildcard, or similarly named branch).
    my @heads = $s =~ /^([0-9a-f]{40,64})\trefs\/heads\/\Q$br\E$/mg;
    return @heads == 1 ? $heads[0] : undef;
}

sub source_urls {
    return $fixture?("$base/repo", (-d "$base/mirror"?"$base/mirror":())):@remote;
}

sub revision_status {
    if ($home_fs && !$fs_child) {
        my @args = @_;
        return owner_file_call(sub {revision_status(@args)});
    }
    my ($r, $primary, $mirror) = @_;
    return 'REMOTE_UNAVAILABLE' unless defined($primary) || defined($mirror);
    return 'MIRROR_ONLY_UNCONFIRMED' unless defined($primary);
    return 'NO_LOCAL_GIT' unless -d "$r/.git" && !-l "$r/.git";
    my ($ok, $top) = capture_status(git($r, 'rev-parse', '--show-toplevel'));
    chomp $top;
    return 'NO_LOCAL_GIT' unless $ok && $top eq $r;
    my ($bok, $br) = capture_status(git($r, 'symbolic-ref', '--quiet', 'HEAD'));
    chomp $br;
    return 'BRANCH_CHANGE' unless $bok && $br eq "refs/heads/$branch";
    return 'REVISION_DIFFERS' unless git_value($r, 'rev-parse', 'HEAD') eq $primary;
    if (needs_version_tags($r)) {
        my $ok = eval{
            version_identity($r);
            1
        };
        return 'VERSION_METADATA_MISSING' unless $ok;
    }
    return 'UP_TO_DATE';
}

sub stage_git {
    if ($home_fs && !$fs_child) {
        my @args = @_;
        my $result = owner_file_call(sub {
            stage_git(@args);
            return {map {$_ => $j->{$_}} qw(
                remote head primary_url primary_head new_id git_legacy_cleanup
                git_version_metadata git_version_remote_sha
            )};
        });
        fail('invalid Git worker result') unless ref($result) eq 'HASH';
        for my $key (qw(
            remote head primary_url primary_head new_id git_legacy_cleanup git_version_metadata
            git_version_remote_sha
        )) {
            $j->{$key} = $result->{$key};
        }
        return;
    }
    my ($retry_capacity) = @_;
    my @urls = source_urls();
    my $k = 0;
    my $primary_head;
    for my $url (@urls) {
        ++$k;
        ui_event("Checking source $url");
        my $head = remote_head($url, $branch);
        # A custom branch must be verified at the authoritative source.
        # A mirror may still serve it if the observed primary HEAD matches.
        fail('custom branch not confirmed at primary source')
            if $k == 1 && !$head && !standard_branch($branch);
        next unless $head;
        $primary_head = $head if $k == 1;
        if ($k>1 && defined($primary_head) && $head ne $primary_head) {
            print "MIRROR BLOCK: differs from observed primary HEAD\n";
            next
        }
        if ($k>1) { $retry_capacity ? $retry_capacity->() : capacity(1);
        } # failed primary consumes disk
        my $download = "$work/download-$k";
        mkdir($download, 0700) or fail('download directory');
        chown($owner, $group, $download) == 1 or fail('download owner');
        my $dest = "$download/tree";
        my $repair;
        my $ok = eval {
            delete @{$j}{qw(git_version_metadata git_version_remote_sha)};
            ui_event("Downloading branch $branch from $url");
            my $mask = umask 0022;
            my $cloned = eval{
                run('timeout', '600', as_owner('git', 'clone', '--no-tags', '--single-branch',
                    '--no-hardlinks', '--branch', $branch, '--', $url, $dest));
                1
            };
            my $err = $@;
            umask $mask;
            die $err unless $cloned;
            ui_event("Checking Git object integrity and version tags");
            $repair = clean_git($dest, $head, $branch, $url, 1);
            my $version_meta = import_version_tags($dest, $url);
            if ($version_meta) {
                my $second = clean_git($dest, $head, $branch, $url, 1);
                $repair = $second if $second;
                fail('version metadata changed during integrity check')
                    unless version_metadata_equal(version_identity($dest), $version_meta);
                $j->{git_version_metadata} = $version_meta;
            }
            clean_git($dest, $head, $branch, $url) if $repair || $version_meta;
            fail('missing required code') unless -f "$dest/perl/cluster.pl" && !-l "$dest/perl"
                && !-l "$dest/perl/cluster.pl" && -d "$dest/data" && !-l "$dest/data"
                && length(capture(git($dest, 'ls-files', '-z', '--', 'data')));
            1
        };
        if (!$ok) {
            ui_event("Source failed; checking permitted fallback (details in log)");
            print "SOURCE FAILED: $url: $@";
            next
        }
        move_tree($dest, "$work/candidate");
        $j->{remote} = $url;
        $j->{head} = $head;
        $j->{primary_url} = $urls[0];
        $j->{primary_head} = $primary_head;
        $j->{new_id} = ident("$work/candidate");
        $j->{git_legacy_cleanup} = $repair if $repair;
        return;
    }
    fail('no verified remote candidate; partial downloads retained');
}

# tar is an unambiguous, deterministic byte stream: SHA-256 includes path,
# content, uid/gid, mode, nanosecond mtime, symlink target, hardlink topology,
# ACL and xattrs. No archive written. atime/ctime are not copy invariants.

# ==========================================================================
# 04. Persistent data, backup and SQLite validation
# ==========================================================================

sub manifest {
    if ($home_fs && !$fs_child) {
        my @args = @_;
        return owner_file_call(sub {manifest(@args)});
    }
    my ($r, @parts) = @_;
    my $normalized = (@parts && $parts[0] eq ':normalized-owners') ? shift(@parts) : 0;
    my $mode_neutral = (@parts && $parts[0] eq ':normalized-mode') ? shift(@parts) : 0;
    my @ownership = $normalized ? ("--owner=$owner", "--group=$group") : ();
    push @ownership, '--mode=a=,ug-s,o-t' if $mode_neutral;
    my $filtered = (@parts && $parts[0] eq ':backup')?shift(@parts):0;
    my $without_dxvars = (@parts && $parts[0] eq ':without-dxvars')?shift(@parts):0;
    my $prune = $filtered?backup_prune($r):undef;
    my %links;
    my $dev = (stat($r))[0];
    for my $part (@parts) {
        walk("$r/$part", sub {
            my ($p, $s) = @_;
            if (!S_ISDIR($s->[2]) && $s->[3]>1) {
                my $k = "$s->[0]:$s->[1]";
                $links{$k}[0]++;
                $links{$k}[1] = $s->[3]
            }
        }, $dev, undef, $prune)
    }

    # A filtered backup may intentionally omit another name of a hardlink.
    # The full rollback and persistence manifests still reject external links.
    if (!$filtered) {
        for my $k(keys %links) {
            fail('hardlink outside copied tree') unless $links{$k}[0] == $links{$k}[1]
        }
    }
    my @filters = $filtered?('--anchored', map {"--exclude=./$_/*"} @backup_empty):();
    push @filters, map {"--exclude=./$_"} backup_reserved($r) if $filtered;
    push @filters, '--anchored', '--exclude=local/DXVars.pm' if $without_dxvars;
    my @c = ('tar', '--format=pax', '--sort=name', '--numeric-owner', '--acls', '--xattrs',
        '--xattrs-include=*', '--selinux', @ownership,
        '--pax-option=exthdr.name=%d/PaxHeaders/%f,delete=atime,delete=ctime', @filters, '-C', $r,
        '-cf', '-', '--', @parts);
    open my $h, '-|', @c or fail('tar pipe');
    binmode $h;
    my $d = Digest::SHA->new(256);
    $d->addfile($h);
    close $h or fail('tar manifest failed');
    return $d->hexdigest;
}

# The user-owned wrapper keeps the exact backup tree private without changing
# its metadata. Only a protected journal can register a restore point.
# Standalone BACKUP only. No source owner/group normalization and no
# unprivileged source traversal. The archive is private to root because it may
# contain files that the installation account could not previously read.
our ($root_backup_verify_path, $root_backup_source_dir);

sub root_backup_fd_path {
    my ($h)=@_;
    fail('closed backup directory handle') unless defined fileno($h);
    return "/proc/$$/fd/".fileno($h);
}
sub root_backup_dir_id {
    my ($h)=@_; my @st=stat($h);
    fail('invalid backup directory handle') unless @st && S_ISDIR($st[2]);
    return "$st[0]:$st[1]";
}
# Walk from an already opened parent rather than following a mutable path
# through the installation account's HOME. No path component may be a symlink.
sub root_backup_open_dir {
    my ($p)=@_;
    path_check($p) unless $p eq '/';
    sysopen my $h,'/',O_RDONLY|O_DIRECTORY|O_NOFOLLOW or fail("open /: $!");
    for my $part (grep {length} split m{/},$p) {
        sysopen my $next,root_backup_fd_path($h)."/$part",O_RDONLY|O_DIRECTORY|O_NOFOLLOW
            or fail("unsafe or unavailable backup directory $p: $!");
        $h=$next;
    }
    return $h;
}
sub root_backup_dir_sync {
    my ($h)=@_; $h->sync or fail("sync backup directory: $!");
}
sub root_backup_destination {
    my ($base)=@_;
    fail('standalone BACKUP requires root') unless $>==0 && !$fs_child;
    fail('backup destination changed') unless sysop_backup_base(1) eq $base;
    my $path=exists_path($base)?$base:dirname($base);
    my $h=root_backup_open_dir($path);
    fail("backup destination is not writable: $path") unless -w root_backup_fd_path($h);
    my ($mb,$mn)=capacity_margin(0,0);
    capacity_check($mb+1048576,$mn+3,0,root_backup_fd_path($h));
    return $h;
}
sub root_backup_tools_check {
    fail('standalone BACKUP requires root') unless $>==0 && !$fs_child;
    for my $t (qw(tar df stat timeout git sync)) {
        fail("missing tool $t") unless find_tool($t);
    }
    fail('runuser missing') if $owner && !find_tool('runuser');
    fail('GNU tar required') unless capture('tar','--version') =~ /GNU tar/;
    zip_require();
}
sub root_backup_inventory {
    my ($tree,$strict)=@_;
    fail('standalone BACKUP requires root') unless $>==0 && !$fs_child;
    no_mounts($tree,1);
    my $h=root_backup_open_dir($tree);
    my $prefix=root_backup_fd_path($h);
    my %skip=map {("$prefix/./$_",1)} (@backup_empty,backup_reserved($tree));
    my %reserved=map {("$prefix/./$_",1)} backup_reserved($tree);
    my ($bytes,$count,$vanished)=(0,0,0); my %seen;
    # The archive reader supports ordinary files, directories and links.
    # Keep existing special-file and privileged-mode policy.
    walk("$prefix/.",sub {
        my ($p,$s)=@_; return if $reserved{$p};
        my $key="$s->[0]:$s->[1]";
        if (!$seen{$key}++) {++$count;$bytes+=entry_bytes($s);}
        fail('backup contains privileged regular file mode') if S_ISREG($s->[2]) && ($s->[2]&06000);
    },(stat($h))[0],$strict?undef:\$vanished,sub {$skip{$_[0]}});
    fail('installation changed during inventory') unless same(ident($tree),root_backup_dir_id($h));
    print "BACKUP inventory uid=0 entries=$count bytes=$bytes; original metadata preserved\n";
    print "NOTICE: $vanished transient entries; recheck after stopping writers.\n" if $vanished;
    return {bytes=>$bytes,inodes=>$count};
}
sub root_backup_stage_leaf {
    my ($name)=@_;
    fail('invalid standalone ZIP name') unless manager_zip_name($name);
    return ".$name.work";
}
# Only this new directory and archive are private. The existing destination is
# never chowned or chmodded. Create/verify the writable destination BEFORE any
# service is stopped, then retain the directory descriptors for the operation.
sub root_backup_prepare {
    my ($base,$name)=@_;
    fail('missing standalone BACKUP journal') unless $j && ($j->{operation}//'') eq 'backup'
        && ($j->{root_backup}//0)==1 && ($j->{backup_path}//'') eq "$base/$name"
        && $j->{state} eq 'PLANNED';
    my $pre=root_backup_destination($base);
    if (!exists_path($base)) {
        # Preserve the historical default directory ownership when possible,
        # so UPDATE can still create an optional backup there. Only creation
        # of a missing directory can use the installation account; archive
        # reading, verification and publication remain root-only. Failure of
        # the optional unprivileged mkdir is not a BACKUP access restriction.
        if ($owner) {
            eval {owner_file_call(sub {
                mkdir($base,0700) or fail("create backup directory: $!");
                chown(-1,$group,$base)==1 or fail('set group of new backup directory');
                chmod(0700,$base)==1 or fail('set mode of new backup directory');
                sync_dir(dirname($base));return 1;
            },1);};
        }
        if (!exists_path($base)) {
            my $parent=root_backup_open_dir(dirname($base));
            my $leaf=root_backup_fd_path($parent).'/'.basename($base);
            mkdir($leaf,0700) or fail("create backup directory $base: $!");
            root_backup_dir_sync($parent);
        }
    }
    my $dir=root_backup_open_dir($base);
    my $bpath=root_backup_fd_path($dir);
    fail('backup destination changed before staging') unless same(ident($base),root_backup_dir_id($dir));
    fail('backup ZIP destination already occupied') if exists_path("$bpath/$name");
    my $leaf=root_backup_stage_leaf($name);
    mkdir("$bpath/$leaf",0700) or fail("create private ZIP staging directory: $!");
    sysopen my $stage,"$bpath/$leaf",O_RDONLY|O_DIRECTORY|O_NOFOLLOW
        or fail("open ZIP staging directory: $!");
    my @s=stat($stage);
    fail('new ZIP staging directory is not private to root') unless @s && $s[4]==0 && ($s[2]&0777)==0700
        && $s[0]==(stat($dir))[0] && same(ident("$bpath/$leaf"),root_backup_dir_id($stage));
    root_backup_dir_sync($dir);
    $j->{backup_base_id}=root_backup_dir_id($dir);
    $j->{backup_stage_id}=root_backup_dir_id($stage);
    checkpoint('PLANNED');
    # Check actual create/sync support, not just access bits, before downtime.
    my $part=root_backup_fd_path($stage)."/$name.partial";
    sysopen my $file,$part,O_RDWR|O_CREAT|O_EXCL|O_NOFOLLOW,0600 or fail("create partial ZIP: $!");
    my @f=stat($file);
    fail('new ZIP staging file is not private to root') unless @f && S_ISREG($f[2]) && $f[3]==1 && $f[4]==0 && ($f[2]&0777)==0600;
    $file->sync or fail('sync empty ZIP staging file');
    root_backup_dir_sync($stage);
    $j->{backup_stage_file_id}="$f[0]:$f[1]";
    checkpoint('PLANNED');
    return {dir=>$dir,stage=>$stage,file=>$file,base=>$base,name=>$name};
}
# Delete only the recorded root-private work directory's own archive member;
# never delete or overwrite a published file or traverse another directory.
sub root_backup_stage_cleanup {
    return unless $j && ($j->{root_backup}//0)==1 && defined($j->{backup_stage_id}) && !$j->{backup_stage_cleaned};
    my $path=$j->{backup_path}//''; my $base=dirname($path); my $name=basename($path);
    fail('invalid root BACKUP journal destination') unless $base eq sysop_backup_base(1) && manager_zip_name($name);
    my $dir=root_backup_open_dir($base); my $bp=root_backup_fd_path($dir);
    fail('backup directory identity changed; private work retained') unless same(root_backup_dir_id($dir),$j->{backup_base_id});
    my $leaf=root_backup_stage_leaf($name); my $sp="$bp/$leaf";
    my @s=lstat($sp);
    if (!@s) {fail("backup stage lstat: $!") unless $! == ENOENT; $j->{backup_stage_cleaned}=1;return 1;}
    fail('backup staging directory identity changed; retained') unless S_ISDIR($s[2]) && $s[4]==0
        && ($s[2]&0777)==0700 && same("$s[0]:$s[1]",$j->{backup_stage_id});
    sysopen my $stage,$sp,O_RDONLY|O_DIRECTORY|O_NOFOLLOW or fail("open backup stage: $!");
    fail('backup stage changed during open') unless same(root_backup_dir_id($stage),$j->{backup_stage_id});
    my $part=root_backup_fd_path($stage)."/$name.partial";
    my @f=lstat($part);
    if (@f) {
        fail('unexpected partial ZIP; retained') unless S_ISREG($f[2]) && $f[4]==0 && ($f[2]&0777)==0600
            && ($f[3]==1 || $f[3]==2)
            && (defined($j->{backup_stage_file_id})?same("$f[0]:$f[1]",$j->{backup_stage_file_id}):($f[7]==0 && $f[3]==1));
        if ($f[3]==2) {
            my @p=lstat("$bp/$name");
            fail('partial ZIP has an unexpected hardlink; retained') unless @p && $p[0]==$f[0] && $p[1]==$f[1];
        }
        unlink($part) or fail("remove own partial ZIP: $!");
        root_backup_dir_sync($stage);
        print "Private ZIP staging file removed; published ZIP (if any) retained.\n";
    } else {fail("partial ZIP lstat: $!") unless $! == ENOENT;}
    fail('backup stage moved; retained') unless same(ident($sp),$j->{backup_stage_id});
    rmdir($sp) or fail("remove empty backup staging directory: $!");
    root_backup_dir_sync($dir);
    $j->{backup_stage_cleaned}=1;
    return 1;
}
sub root_backup_cleanup_warn {
    my $ok=eval {root_backup_stage_cleanup();1};
    print STDERR "WARNING: private ZIP staging cleanup not completed: $@" unless $ok;
    return $ok;
}
# The private file never becomes visible under the final name until the full
# archive and independent ZIP verification have passed. link() is no-replace.
sub root_backup_zip {
    my ($ctx)=@_;
    fail('standalone archive must run as root') unless $>==0 && !$fs_child;
    my ($dir,$stage,$fh,$base,$name)=@$ctx{qw(dir stage file base name)};
    my $bp=root_backup_fd_path($dir); my $sp=root_backup_fd_path($stage);
    my $part="$sp/$name.partial"; my $dest="$bp/$name";
    fail('backup staging identity changed') unless same(root_backup_dir_id($dir),$j->{backup_base_id})
        && same(root_backup_dir_id($stage),$j->{backup_stage_id});
    my @f=stat($fh); my @l=lstat($part);
    fail('backup staging file changed') unless @f && @l && $f[4]==0 && $f[3]==1 && $f[7]==0
        && ($f[2]&0777)==0600 && same("$f[0]:$f[1]",$j->{backup_stage_file_id})
        && $l[0]==$f[0] && $l[1]==$f[1];
    my $source=root_backup_open_dir($root);
    my $source_id=root_backup_dir_id($source);
    fail('backup source identity changed') unless same($source_id,$j->{old_id}) && same(ident($root),$source_id);
    local $ENV{TAR_OPTIONS}; delete $ENV{TAR_OPTIONS};
    local $root_backup_source_dir=root_backup_fd_path($source);
    local $root_backup_verify_path=$part;
    root_backup_inventory($root,1);
    my $measured=zip_measure_source($root);
    my $portable=zip_source_stream($root,1);
    my $m={format=>'DXSpider Manager ZIP/PAX',schema=>1,created=>time,source_uid=>$owner,source_gid=>$group,
        revision=>zip_revision($root),excluded_contents=>[ @backup_empty ],tar_bytes=>$measured->{bytes},
        payload_sha=>$measured->{sha},portable_sha=>$portable->{sha}};
    my @reserved=backup_reserved($root);
    $m->{excluded_root_entries}=\@reserved if @reserved;
    zip_manifest_valid($m); my $raw=$json->encode($m)."\n";
    my $budget=zip_compressed_budget($measured->{compressed});
    my ($mb,$mn)=capacity_margin($budget,2);capacity_check($budget+$mb,2+$mn,1,$bp);
    binmode $fh;
    my $z=IO::Compress::Zip->new($fh,Name=>'manifest.json',Zip64=>1,Level=>6,AutoClose=>0);
    unless($z) {no warnings 'once';fail('ZIP initialization: '.$IO::Compress::Zip::ZipError);}
    $z->print($raw) or fail('ZIP manifest write');
    $z->newStream(Name=>'spider.tar',Zip64=>1,Level=>6) or fail('ZIP payload stream');
    inject('crash-backup-partial');
    my $last=0;
    my $written=zip_source_stream($root,0,sub {
        $z->print($_[0]) or fail('ZIP payload write');
        my $pos=(stat($fh))[7];fail('ZIP exceeded measured capacity bound') if $pos>$budget;
        if($pos-$last>=32*1048576) {capacity_check($budget-$pos+$mb,$mn,1,$bp);$last=$pos;}
    });
    fail('backup source changed during ZIP creation') unless $written->{sha} eq $m->{payload_sha} && $written->{bytes}==$m->{tar_bytes};
    $z->close or fail('ZIP close');$fh->flush or fail('ZIP flush');
    my $bytes=(stat($fh))[7];fail('ZIP exceeded measured capacity bound') if $bytes>$budget;
    capacity_check($mb,$mn,1,$bp);
    $fh->sync or fail('ZIP sync');
    my $point={path=>$part,sha=>$m->{payload_sha},meta_sha=>sha256_hex($raw)};
    zip_verify_point($point,undef,1);
    no_mounts($root,1);
    fail('backup source changed after archive') unless same(ident($root),$source_id)
        && zip_source_stream($root,0)->{sha} eq $m->{payload_sha};
    fail('backup destination changed before publication') unless sysop_backup_base(1) eq $base
        && same(ident($base),$j->{backup_base_id})
        && same(ident("$bp/".root_backup_stage_leaf($name)),$j->{backup_stage_id});
    fail('backup staging file changed before publication') unless same(join(':',(lstat($part))[0,1]),$j->{backup_stage_file_id});
    fail('backup destination occupied') if exists_path($dest);
    link($part,$dest) or fail("publish ZIP without overwrite: $!");
    root_backup_dir_sync($dir);
    inject('crash-backup-published');
    fail('published ZIP identity mismatch') unless same(join(':',(lstat($dest))[0,1]),$j->{backup_stage_file_id});
    root_backup_stage_cleanup();
    my @d=lstat("$base/$name");
    fail('published ZIP moved or modified') unless @d && same("$d[0]:$d[1]",$j->{backup_stage_file_id})
        && $d[3]==1 && $d[4]==0 && ($d[2]&0777)==0600 && $d[7]==$bytes;
    close $fh or fail('close verified ZIP file');
    print "BACKUP ZIP verified and published as root, mode 0600.\n";
    return {sha=>$m->{payload_sha},meta_sha=>sha256_hex($raw),bytes=>$bytes,created=>$m->{created},path=>"$base/$name"};
}

# Root-owned private archives can be listed/verified by the root supervisor.
# For extraction the existing non-root worker receives only an already opened,
# verified archive descriptor. It never needs permission on the backup folder.
sub root_private_zip {
    my ($p)=@_;
    return 0 unless $>==0 && !$fs_child && defined($p) && $p =~ /\.zip\z/;
    my @s=lstat($p);
    return @s && S_ISREG($s[2]) && $s[4]==0 && ($s[2]&0777)==0600 && $s[3]==1
        && (realpath($p)//'') eq $p;
}
sub zip_stat_key {
    my ($s)=@_;
    return join(':',@$s[0,1,2,3,4,5,7,9,10]);
}

sub sysop_backup_base {
    my ($standalone) = @_;
    my @pw = getpwuid($owner);
    fail('backup requires a known installation account') unless @pw;
    return validate_backup_home($pw[7], $standalone);
}

sub validate_backup_home {
    my ($home, $standalone) = @_;
    if ($standalone) {
        fail('unsafe backup HOME') unless defined($home) && $home =~ m{^/} && $home ne '/'
            && -d $home && (realpath($home)//'') eq $home;
        my $base="$home/backups";
        fail('backup destination overlaps installation') if under($base,$root) || under($root,$base);
        if (exists_path($base)) {
            fail('unsafe backup directory (not a real directory)') unless -d $base && !-l $base
                && (realpath($base)//'') eq $base;
        }
        return $base;
    }
    fail('unsafe backup HOME') unless defined($home) && $home =~ m{^/} && $home ne '/'
        && (realpath($home)//'') eq $home && (stat($home))[4] == $owner;
    my $base = "$home/backups";
    fail('backup destination overlaps installation') if under($base,$root) || under($root,$base);
    my $check = exists_path($base)?$base:$home;
    fail('backup HOME must be on the installation filesystem') unless $standalone || (stat($check))[0] == (stat($root))[0];
    if (exists_path($base)) {
        my @st = lstat($base);
        fail('unsafe backup directory (requires owner and mode 0700)')
            unless @st && S_ISDIR($st[2]) && $st[4] == $owner
                && ($st[2]&0777) == 0700 && (realpath($base)//'') eq $base;
        no_mounts($base,$standalone);
    }
    return $base;
}

sub external_backup_copy {
    my ($base,$name) = @_;
    return owner_file_call(sub {
        fail('backup base changed') unless sysop_backup_base() eq $base;
        unless (exists_path($base)) {
            mkdir($base,0700) or fail("mkdir $base: $!");
            chown($owner,$group,$base) == 1 or fail('backup base ownership') if $> == 0;
            chmod(0700,$base) or fail('backup base mode');
            sync_dir(dirname($base));
        }
        fail('backup base changed') unless sysop_backup_base() eq $base;
        my $stage = "$base/.$name.partial";
        my $dest = "$base/$name";
        fail('backup destination already exists') if exists_path($stage) || exists_path($dest);
        mkdir($stage,0700) or fail('backup staging mkdir');
        chown($owner,$group,$stage) == 1 or fail('backup staging ownership') if $> == 0;
        chmod(0700,$stage) or fail('backup staging mode');
        my $sha = copy_backup($root,"$stage/spider");
        sync_tree($stage);
        move_tree($stage,$dest);
        return $sha;
    },1);
}

# Autonomous ZIP format: manifest.json + one compressed POSIX PAX tree stream.
# No intermediate tree or uncompressed archive is written during backup.
sub zip_require {
    my ($manifest_only)=@_;
    require IO::Compress::Zip;
    require IO::Uncompress::Unzip;
    require Compress::Raw::Zlib;
    fail('missing tool unzip (required for independent ZIP verification)') unless $manifest_only || find_tool('unzip');
    return 1;
}

sub backup_zip_name {
    my ($v) = @_;
    my $b = valid_branch($v->{branch}) ? $v->{branch} : 'unknown';
    # Never place a slash or an excessively long ref in a ZIP filename.
    # The exact branch is always retained in the ZIP revision manifest.
    $b = 'custom-'.substr(sha256_hex($b),0,16)
        unless $b =~ /\A[A-Za-z0-9_][A-Za-z0-9._+-]{0,79}\z/;
    my ($d) = ($v->{describe}//'') =~ /\A(\d+(?:\.\d+)*-\d+)-g[0-9a-f]+\z/;
    return 'spider-'.$b.'-'.($d//'unknown').'-'.POSIX::strftime('%Y%m%d-%H%M%S',gmtime(time))
        .'-'.substr(random_token(),0,12).'.zip';
}
sub manager_zip_name {
    return defined($_[0]) && $_[0] =~ /\Aspider-[A-Za-z0-9_][A-Za-z0-9._+-]{0,79}-(?:\d+(?:\.\d+)*-\d+|unknown)-\d{8}-\d{6}-[0-9a-f]{12}\.zip\z/;
}
sub zip_tar_command {
    my ($r, $portable) = @_;
    return ('tar','--format=pax','--sort=name','--numeric-owner','--acls','--xattrs',
        '--xattrs-include=*','--selinux',($portable?('--owner=0','--group=0'):()),
        '--pax-option=exthdr.name=%d/PaxHeaders/%f,delete=atime,delete=ctime',
        '--anchored',map({"--exclude=./$_/*"} @backup_empty),
        map({"--exclude=./$_"} backup_reserved($r)),(defined($root_backup_source_dir)?('--one-file-system'):()),
        '-C',($root_backup_source_dir//$r),'-cf','-','--','.');
}
sub zip_source_stream {
    my ($r,$portable,$sink) = @_;
    open my $h,'-|',zip_tar_command($r,$portable) or fail('backup tar pipe');
    binmode $h;
    my $sha=Digest::SHA->new(256); my $bytes=0;
    my $ok=eval {
        while (1) {
            my $n=read($h,my $buf,65536);
            fail('backup tar read') unless defined $n;
            last unless $n;
            $bytes+=$n; $sha->add($buf); $sink->($buf) if $sink;
        }
        1;
    };
    my $e=$@; my $closed=close $h;
    die $e unless $ok;
    fail('backup tar failed or source changed') unless $closed;
    return {sha=>$sha->hexdigest,bytes=>$bytes};
}

# Measure the actual deflated stream without writing any bytes to disk. The
# ZIP headers/manifest receive a separate conservative allowance. The source
# is measured only after writer quiescence and checked again while archiving.
sub zip_measure_source {
    my ($r)=@_;
    my ($def,$status)=Compress::Raw::Zlib::Deflate->new(
        -WindowBits=>-Compress::Raw::Zlib::MAX_WBITS(),-Level=>6,-AppendOutput=>0);
    fail('cannot initialize ZIP size measurement') unless $def && $status==Compress::Raw::Zlib::Z_OK();
    my $compressed=0;
    my $raw=zip_source_stream($r,0,sub {
        my $output='';
        fail('ZIP compression measurement failed') unless $def->deflate($_[0],$output)==Compress::Raw::Zlib::Z_OK();
        $compressed+=length($output);
    });
    my $last='';
    fail('ZIP compression flush failed') unless $def->flush($last)==Compress::Raw::Zlib::Z_OK();
    $compressed+=length($last);
    $raw->{compressed}=$compressed;
    return $raw;
}
sub zip_compressed_budget {
    my ($compressed)=@_;
    return $compressed+1048576+int($compressed/100);
}
sub zip_manifest_valid {
    my ($m)=@_;
    fail('unsupported ZIP backup manifest') unless ref($m) eq 'HASH'
        && ($m->{format}//'') eq 'DXSpider Manager ZIP/PAX' && ($m->{schema}//0)==1;
    for my $k (qw(created tar_bytes source_uid source_gid)) {
        fail("invalid ZIP manifest $k") unless defined($m->{$k}) && !ref($m->{$k})
            && $m->{$k} =~ /\A\d+\z/ && $m->{$k}<=9007199254740991;
    }
    fail('invalid ZIP tar length') unless $m->{tar_bytes}>=1024 && $m->{tar_bytes}%512==0;
    fail('invalid ZIP creation time') unless $m->{created}>0 && $m->{created}<=time+86400;
    for my $k (qw(payload_sha portable_sha)) {
        fail("invalid ZIP manifest $k") unless ($m->{$k}//'') =~ /\A[0-9a-f]{64}\z/;
    }
    my $v=$m->{revision};
    fail('invalid ZIP revision metadata') unless ref($v) eq 'HASH'
        && (valid_branch($v->{branch}) || (!ref($v->{branch}) && ($v->{branch}//'') =~ /\A(?:unknown|detached)\z/))
        && ($v->{head}//'') =~ /\A(?:[0-9a-f]{40,64}|unknown)\z/
        && ($v->{describe}//'') =~ /\A(?:\d+(?:\.\d+)*-\d+-g[0-9a-f]+|unavailable)\z/;
    fail('invalid ZIP exclusions') unless ref($m->{excluded_contents}) eq 'ARRAY'
        && $json->encode($m->{excluded_contents}) eq $json->encode(\@backup_empty);
    if (exists $m->{excluded_root_entries}) {
        my $entries=$m->{excluded_root_entries};
        fail('invalid ZIP reserved root exclusions') unless ref($entries) eq 'ARRAY'
            && @$entries==1 && defined($entries->[0]) && !ref($entries->[0])
            && $entries->[0] eq 'lost+found';
    }
    return $m;
}
sub zip_revision {
    my ($r)=@_; my $v=ui_revision($r);
    return {branch=>(valid_branch($v->{branch}) || ($v->{branch}//'') eq 'detached') ? $v->{branch}:'unknown',
        head=>($v->{head}//'') =~ /\A[0-9a-f]{40,64}\z/ ? $v->{head}:'unknown',
        describe=>($v->{describe}//'') =~ /\A\d+(?:\.\d+)*-\d+-g[0-9a-f]+\z/ ? $v->{describe}:'unavailable'};
}
sub zip_open_archive {
    my ($p,$opened,$expected)=@_;
    zip_require(1); path_check($p);
    my $internal=$>==0 && !$fs_child && defined($root_backup_verify_path) && $p eq $root_backup_verify_path;
    fail('unsafe ZIP path') unless $p =~ /\.zip(?:\.partial)?\z/ && $p !~ /[\*?\[\]]/
        && ($internal || $opened || (realpath($p)//'') eq $p);
    my ($h,@l);
    if ($opened) {
        fail('invalid inherited private ZIP descriptor') unless $fs_child && ref($expected) eq 'ARRAY'
            && $expected->[4]==0 && ($expected->[2]&0777)==0600 && $expected->[3]==1;
        $h=$opened; @l=stat($h);
        fail('inherited ZIP changed') unless @l && zip_stat_key(\@l) eq zip_stat_key($expected);
        seek($h,0,0) or fail('seek inherited ZIP');
    } else {
        my $dir;
        my $openpath=$p;
        if ($>==0 && !$fs_child && !$internal) {
            $dir=root_backup_open_dir(dirname($p));
            $openpath=root_backup_fd_path($dir).'/'.basename($p);
        }
        sysopen $h,$openpath,O_RDONLY|O_NOFOLLOW|O_NONBLOCK or fail("open ZIP: $!");
        @l=lstat($p);
    }
    my @s=stat($h);
    fail('unsafe ZIP file') unless @s && @l && S_ISREG($s[2]) && $s[3]==1
        && !($s[2]&0022) && $s[0]==$l[0] && $s[1]==$l[1]
        && $s[7]>0 && ($s[4]==$> || $s[4]==0);
    binmode $h;
    my $u=IO::Uncompress::Unzip->new($h,Strict=>1,Transparent=>0,AutoClose=>0);
    unless($u) {no warnings 'once'; fail('invalid ZIP: '.$IO::Uncompress::Unzip::UnzipError);}
    fail('ZIP first member must be manifest.json') unless ($u->getHeaderInfo->{Name}//'') eq 'manifest.json';
    my $raw='';
    while (1) {
        my $n=$u->read(my $buf,16384);
        fail('ZIP manifest read failed') unless defined($n) && $n>=0;
        last unless $n; $raw.=$buf;
        fail('ZIP manifest too large') if length($raw)>65536;
    }
    my $m=eval {$json->decode($raw)};
    fail('invalid ZIP JSON manifest') if $@;
    zip_manifest_valid($m);
    fail('ZIP second member must be spider.tar') unless $u->nextStream()==1
        && ($u->getHeaderInfo->{Name}//'') eq 'spider.tar';
    return ($h,$u,$m,sha256_hex($raw),\@s);
}
sub zip_file_unchanged {
    my ($p,$h,$s,$fd_only)=@_;
    my @now=stat($h); my @l=$fd_only && $fs_child?@now:lstat($p);
    fail('ZIP file changed during verification') unless @now && @l
        && join(':',@now[0,1,2,3,4,5,7,9,10]) eq join(':',@$s[0,1,2,3,4,5,7,9,10])
        && join(':',@l[0,1,2,3,4,5,7,9,10]) eq join(':',@$s[0,1,2,3,4,5,7,9,10]);
}
sub zip_standard_check {
    my ($p)=@_;
    zip_require();
    # Independent central-directory and CRC verification by standard unzip.
    local @ENV{qw(UNZIP UNZIPOPT ZIPINFO ZIPINFOOPT)};
    delete @ENV{qw(UNZIP UNZIPOPT ZIPINFO ZIPINFOOPT)};
    open my $fh,'-|','unzip','-Z1',$p or fail('ZIP member listing');
    my $names='';
    while (1) { my $n=read($fh,my $b,1024); fail('ZIP member listing read') unless defined $n;
        last unless $n; $names.=$b; if(length($names)>1024){close $fh;fail('unexpected ZIP members')} }
    close $fh or fail('invalid ZIP central directory');
    fail('unexpected ZIP members or order') unless $names eq "manifest.json\nspider.tar\n";
    run('unzip','-tqq',$p);
    return 1;
}
sub pax_tar_number {
    my ($s)=@_;
    if (ord(substr($s,0,1))&128) {
        my @b=unpack('C*',$s); fail('negative tar number') if $b[0]&64;
        $b[0]&=127; my $n=0;
        for (@b) { $n=$n*256+$_; fail('tar number too large') if $n>9007199254740991; }
        return $n;
    }
    $s =~ s/\A[ \0]+|[ \0]+\z//g;
    fail('invalid tar octal number') unless $s =~ /\A[0-7]+\z/;
    my $n=oct($s); fail('tar number too large') if $n>9007199254740991; return $n;
}
sub pax_tar_text {
    my ($s)=@_; $s =~ s/\0.*\z//s; return $s;
}
sub pax_path {
    my ($p)=@_;
    fail('unsafe tar member path') if !defined($p) || !length($p) || $p =~ /\x00/ || $p =~ m{^/};
    $p =~ s{\A\./}{}; $p =~ s{/\z}{};
    return '.' if $p eq '' || $p eq '.';
    fail('unsafe tar member path') if $p =~ m{(?:^|/)\.\.?(/|$)|//} || length($p)>4096;
    return $p;
}
sub pax_records {
    my ($s)=@_; my %p;
    while(length $s) {
        fail('malformed PAX record') unless $s =~ /\A([1-9]\d{0,8}) /;
        my $n=0+$1; my $prefix=length($1)+1;
        fail('malformed PAX length') if $n<=$prefix+2 || $n>length($s);
        my $r=substr($s,0,$n,'');
        fail('malformed PAX record ending') unless substr($r,-1) eq "\n";
        my ($key,$val)=split /=/,substr($r,$prefix,$n-$prefix-1),2;
        fail('duplicate or unsupported PAX keyword') unless defined($val) && !exists($p{$key})
            && $key =~ /\A(?:path|linkpath|size|mtime|atime|ctime|uid|gid|uname|gname|hdrcharset|SCHILY\.acl\.(?:access|default)|SCHILY\.xattr\.(?:user\.[^\x00-\x20=]+|system\.posix_acl_(?:access|default)|security\.selinux)|RHT\.security\.selinux)\z/;
        $p{$key}=$val;
    }
    return \%p;
}

# Validate every PAX member before it is sent to GNU tar. Do not pass arbitrary
# tar types, duplicate paths, parent traversal, links through symlink parents,
# external hardlinks, privileged file modes or unknown PAX extraction options.
# The extractor also uses GNU tar's own safe default path handling. Memory is
# bounded per entry; regular file data is streamed in 64 KiB chunks.
sub zip_scan_payload {
    my ($u,$m,$sink,$limits)=@_;
    my $total=0; my $sha=Digest::SHA->new(256); my $bytes=0; my $inodes=0;
    my %seen; my ($pax,$pending); my $end=0;
    my $read=sub {
        my ($need)=@_; my $s='';
        while(length($s)<$need) {
            my $n=$u->read(my $b,$need-length($s));
            fail('truncated or corrupt ZIP payload') unless defined($n) && $n>0;
            $s.=$b;
        }
        $total+=length($s); fail('ZIP payload exceeds declared length') if $total>$m->{tar_bytes};
        $sha->add($s); return $s;
    };
    my $emit=sub {$sink->($_[0]) if $sink};
    my $zeros="\0" x 512;
    while($total<$m->{tar_bytes}) {
        my $h=$read->(512);
        if($h eq $zeros) {
            fail('dangling PAX header') if $pax;
            fail('missing second tar end block') unless $read->(512) eq $zeros;
            $emit->($h.$zeros);
            while($total<$m->{tar_bytes}) {
                my $n=$m->{tar_bytes}-$total; $n=65536 if $n>65536;
                my $z=$read->($n); fail('unexpected data after tar end') if $z =~ /[^\0]/; $emit->($z);
            }
            $end=1; last;
        }
        my $sum=pax_tar_number(substr($h,148,8));
        my $check=$h; substr($check,148,8)=' 'x8;
        fail('invalid PAX tar header checksum/magic') unless unpack('%32C*',$check)==$sum
            && substr($h,257,6) eq "ustar\0";
        my $type=substr($h,156,1); my $size=pax_tar_number(substr($h,124,12));
        if($type eq 'x') {
            fail('nested or oversized PAX metadata') if $pax || !$size || $size>16*1048576;
            my $n=512*int(($size+511)/512); my $data=$read->($n);
            $pax=pax_records(substr($data,0,$size)); $pending=$h.$data; next;
        }
        fail('unsupported tar member type') unless $type =~ /\A(?:[0125]|\0)\z/;
        $type='0' if $type eq "\0";
        my $name=pax_tar_text(substr($h,0,100)); my $prefix=pax_tar_text(substr($h,345,155));
        $name="$prefix/$name" if length $prefix;
        # Also reject traversal in the fallback header when a PAX override is present.
        pax_path($name);
        my $path=pax_path($pax && exists($pax->{path})?$pax->{path}:$name);
        if($pax && exists($pax->{size})) {
            fail('invalid PAX size') unless $pax->{size}=~/\A\d+\z/ && $pax->{size}<=9007199254740991;
            $size=0+$pax->{size};
        }
        my $mode=pax_tar_number(substr($h,100,8));
        fail('privileged tar file mode') if ($type eq '0' || $type eq '1') && ($mode&06000);
        fail('duplicate tar path') if exists $seen{$path};
        fail('tar must begin with root directory') unless keys(%seen) || ($path eq '.' && $type eq '5');
        if($path ne '.') {
            my $parent=dirname($path);
            fail('tar member parent missing or not a real directory') unless ($seen{$parent}//'') eq 'dir';
        }
        for my $excluded (@backup_empty) {
            fail('excluded backup directory contains payload') if index($path,"$excluded/")==0;
            fail('excluded backup entry is not a directory') if $path eq $excluded && $type ne '5';
        }
        for my $excluded (@{$m->{excluded_root_entries}//[]}) {
            fail('excluded filesystem entry present in ZIP') if $path eq $excluded || index($path,"$excluded/")==0;
        }
        if($type eq '1') {
            my $link=pax_path($pax && exists($pax->{linkpath})?$pax->{linkpath}:pax_tar_text(substr($h,157,100)));
            fail('tar hardlink target is not an earlier regular file') unless ($seen{$link}//'') eq 'file';
        }
        if($type eq '2') {
            my $link=$pax && exists($pax->{linkpath})?$pax->{linkpath}:pax_tar_text(substr($h,157,100));
            fail('unsafe tar symlink target') if $link =~ /\x00/ || !length($link) || length($link)>4096;
        }
        fail('unexpected payload for non-regular tar entry') if $type ne '0' && $size;
        if($pax && ($m->{source_uid}!=$owner || $m->{source_gid}!=$group)) {
            fail('cross-account restore requires ACL review') if grep {/^SCHILY\.(?:acl\.|xattr\.system\.posix_acl_)/} keys %$pax;
        }
        $seen{$path}= $type eq '5'?'dir':$type eq '2'?'symlink':'file';
        ++$inodes; $bytes+=4096+4096*int(($size+4095)/4096)+($pending?length($pending):0);
        fail('ZIP entry limit exceeded') if $inodes>1000000;
        fail('insufficient extraction capacity') if $limits && !capacity_fits($limits->{bytes},$limits->{inodes},$bytes,$inodes);
        $emit->(($pending//'').$h); undef $pax; undef $pending;
        my $remaining=512*int(($size+511)/512);
        while($remaining) {my $n=$remaining>65536?65536:$remaining; $emit->($read->($n)); $remaining-=$n;}
    }
    fail('tar end marker missing') unless $end;
    my $n=$u->read(my $extra,1); fail('ZIP payload length or CRC mismatch') unless defined($n) && $n==0;
    fail('ZIP payload SHA-256 mismatch') unless $sha->hexdigest eq $m->{payload_sha};
    fail('unexpected extra ZIP stream') unless $u->nextStream()==0;
    for my $d (@persistent,'perl') {fail("ZIP missing required directory $d") unless ($seen{$d}//'') eq 'dir';}
    for my $f ('local/DXVars.pm','perl/cluster.pl') {fail("ZIP missing required regular file $f") unless ($seen{$f}//'') eq 'file';}
    return {bytes=>$bytes,inodes=>$inodes,sqlite_bytes=>0,sqlite_inodes=>0};
}
sub zip_read_point {
    my ($p)=@_;
    return owner_file_call(sub {zip_read_point($p)},1) if !$fs_child && $owner && !root_private_zip($p);
    fail('select a published .zip file, not a partial archive') unless $p =~ /\.zip\z/;
    fail('ZIP source overlaps installation or transaction') if under($p,$root) || (defined($work) && under($p,$work));
    my ($h,$u,$m,$ms,$s)=zip_open_archive($p);
    zip_file_unchanged($p,$h,$s); $u->close; close $h;
    return {kind=>'zip',external=>1,path=>$p,workspace=>dirname($p),sha=>$m->{payload_sha},meta_sha=>$ms,
        updated=>$m->{created},display=>$m->{revision}};
}
sub zip_verify_point {
    my ($point,$limits,$standard)=@_;
    my $internal=$>==0 && !$fs_child && defined($root_backup_verify_path) && $point->{path} eq $root_backup_verify_path;
    return owner_file_call(sub {zip_verify_point($point,$limits,$standard)},1)
        if !$fs_child && $owner && !$internal && !root_private_zip($point->{path});
    my ($h,$u,$m,$ms,$st)=zip_open_archive($point->{path});
    fail('ZIP manifest changed since selection') unless $ms eq $point->{meta_sha} && $m->{payload_sha} eq $point->{sha};
    my $size=zip_scan_payload($u,$m,undef,$limits);
    zip_standard_check(($>==0 && $st->[4]==0)?root_backup_fd_path($h):$point->{path}) if $standard;
    zip_file_unchanged($point->{path},$h,$st); $u->close; close $h;
    return {manifest=>$m,size=>$size};
}
sub zip_capacity_limits {
    my ($free,$in)=available_capacity();
    # Use the minimum operational reserve rather than 5% of all free space for
    # the streaming upper limit. A second exact capacity check follows scan.
    my ($mb,$mn)=capacity_margin(0,0);
    fail('insufficient extraction reserve') unless capacity_fits($free,$in,$mb+1,$mn+1);
    return {bytes=>$free-$mb,inodes=>defined($in)?$in-$mn:undef};
}
sub zip_extract_point {
    my ($point,$dest,$checked,$opened,$expected)=@_;
    if (!$fs_child && $owner) {
        if (root_private_zip($point->{path})) {
            $checked//=zip_verify_point($point,zip_capacity_limits(),1);
            my ($h,$u,$m,$ms,$st)=zip_open_archive($point->{path});
            fail('ZIP changed before owner extraction') unless $ms eq $point->{meta_sha} && $m->{payload_sha} eq $point->{sha}
                && $st->[4]==0 && ($st->[2]&0777)==0600;
            $u->close;zip_file_unchanged($point->{path},$h,$st);
            my $result=owner_file_call(sub {zip_extract_point($point,$dest,$checked,$h,$st)},1);
            zip_file_unchanged($point->{path},$h,$st);close $h;
            return $result;
        }
        return owner_file_call(sub {zip_extract_point($point,$dest,$checked)},1);
    }
    $checked//=zip_verify_point($point,zip_capacity_limits(),1);
    my $size=$checked->{size}; my ($mb,$mn)=capacity_margin($size->{bytes},$size->{inodes});
    capacity_check($size->{bytes}+$mb,$size->{inodes}+$mn,1);
    fail('restore candidate already exists') if exists_path($dest);
    mkdir($dest,0700) or fail("restore candidate mkdir: $!");
    my $id=ident($dest);
    my $ok=eval {
        my ($h,$u,$m,$ms,$st)=zip_open_archive($point->{path},$opened,$expected);
        fail('ZIP changed before extraction') unless $ms eq $point->{meta_sha} && $m->{payload_sha} eq $point->{sha};
        local $SIG{PIPE}='IGNORE';
        open my $out,'|-','tar','--extract','--file=-','--directory='.$dest,'--numeric-owner',
            '--no-same-owner','--same-permissions','--acls','--xattrs','--xattrs-include=*','--selinux',
            '--delay-directory-restore' or fail('restore tar pipe');
        binmode $out;
        my $worked=eval {zip_scan_payload($u,$m,sub {print {$out} $_[0] or fail('tar extraction write failed')},
            {bytes=>$size->{bytes},inodes=>$size->{inodes}});1};
        my $e=$@; my $closed=close $out;
        die $e unless $worked; fail('tar extraction failed') unless $closed;
        zip_file_unchanged($point->{path},$h,$st,$opened?1:0);$u->close;close $h;
        fail('restore candidate identity changed') unless same(ident($dest),$id);
        # Compare the full metadata/content stream with neutral numeric ownership
        # before applying the existing candidate-only permission normalization.
        manifest($dest,'.');
        for my $part (@backup_empty) {
            my $d="$dest/$part"; next unless exists_path($d);
            fail('unsafe excluded directory after extraction') unless -d $d && !-l $d;
            opendir my $dh,$d or fail('cannot inspect excluded directory');
            my @children=grep {$_ ne '.' && $_ ne '..'} readdir $dh; closedir $dh;
            fail('excluded directory not empty after extraction') if @children;
        }
        my $portable=zip_source_stream($dest,1);
        fail('extracted ZIP content or metadata mismatch') unless $portable->{sha} eq $m->{portable_sha};
        my $v=zip_revision($dest);
        fail('ZIP Git revision mismatch') unless $json->encode($v) eq $json->encode($m->{revision});
        owner_tree_preflight($dest);
        my $content=manifest($dest,':normalized-mode','.');
        normalize_candidate_modes($dest,0);
        fail('ZIP restore content changed during permission normalization') unless manifest($dest,':normalized-mode','.') eq $content;
        sync_tree($dest);
        1;
    };
    if(!$ok) { my $e=$@; eval {remove_candidate_part($dest) if same(ident($dest),$id);}; print STDERR $@ if $@; die $e; }
    return manifest($dest,'.');
}
sub external_backup_zip {
    my ($base,$name,$standalone)=@_;
    return owner_file_call(sub {external_backup_zip($base,$name,$standalone)},1) if !$fs_child && $owner;
    zip_require(); fail('invalid backup ZIP name') unless manager_zip_name($name);
    fail('backup base changed') unless sysop_backup_base($standalone) eq $base;
    unless(exists_path($base)) {
        mkdir($base,0700) or fail("mkdir backup base: $!");
        chown($owner,$group,$base)==1 or fail('backup base owner') if $>==0;
        chmod(0700,$base) or fail('backup base mode'); sync_dir(dirname($base));
    }
    fail('backup base changed') unless sysop_backup_base($standalone) eq $base;
    my $base_id=ident($base); my $source_id=ident($root);
    no_mounts($root,$standalone);
    # Repeat the filtered access and safety check in the actual archive worker.
    backup_preflight($root,1,$standalone);
    my $measured=zip_measure_source($root);
    my $portable=zip_source_stream($root,1);
    my $m={format=>'DXSpider Manager ZIP/PAX',schema=>1,created=>time,source_uid=>$owner,source_gid=>$group,
        revision=>zip_revision($root),excluded_contents=>[ @backup_empty ],tar_bytes=>$measured->{bytes},
        payload_sha=>$measured->{sha},portable_sha=>$portable->{sha}};
    my @reserved=backup_reserved($root);
    $m->{excluded_root_entries}=\@reserved if @reserved;
    zip_manifest_valid($m); my $raw=$json->encode($m)."\n";
    my $budget=zip_compressed_budget($measured->{compressed});
    my ($mb,$mn)=capacity_margin($budget,2);capacity_check($budget+$mb,2+$mn,1,$standalone?$base:undef);
    my $dest="$base/$name"; my $stage="$dest.partial";
    fail('backup ZIP destination occupied') if exists_path($dest)||exists_path($stage);
    sysopen my $fh,$stage,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW,0600 or fail("create partial ZIP: $!");
    my @f=stat($fh); binmode $fh;
    my $ok=eval {
        chown($owner,$group,$fh)==1 or fail('backup ZIP owner') if $>==0;
        chmod(0600,$fh)==1 or fail('backup ZIP mode');
        my $z=IO::Compress::Zip->new($fh,Name=>'manifest.json',Zip64=>1,Level=>6,AutoClose=>0);
        unless($z) {no warnings 'once'; fail('ZIP initialization: '.$IO::Compress::Zip::ZipError);}
        $z->print($raw) or fail('ZIP manifest write');
        $z->newStream(Name=>'spider.tar',Zip64=>1,Level=>6) or fail('ZIP payload stream');
        my $last_check=0;
        my $written=zip_source_stream($root,0,sub {$z->print($_[0]) or fail('ZIP payload write');
            my $position=(stat($fh))[7]; fail('ZIP exceeded measured capacity bound') if $position>$budget;
            if($position-$last_check>=32*1048576) {
                capacity_check($budget-$position+$mb,$mn,1,$standalone?$base:undef); $last_check=$position;
            }
        });
        fail('backup source changed during ZIP creation') unless $written->{sha} eq $m->{payload_sha} && $written->{bytes}==$m->{tar_bytes};
        $z->close or fail('ZIP close'); $fh->flush or fail('ZIP flush');
        fail('ZIP exceeded measured capacity bound') if (stat($fh))[7]>$budget;
        capacity_check($mb,$mn,1,$standalone?$base:undef);
        $fh->sync or fail('ZIP sync'); close $fh or fail('ZIP close file');
        my $p={path=>$stage,sha=>$m->{payload_sha},meta_sha=>sha256_hex($raw)};
        zip_verify_point($p,undef,1);
        fail('backup source identity changed') unless same(ident($root),$source_id);
        fail('backup source changed after archive') unless manifest($root,':backup','.') eq $m->{payload_sha};
        fail('backup base identity changed') unless same(ident($base),$base_id);
        if ($standalone) {
            no_mounts($root,1);
            fail('backup base changed') unless sysop_backup_base(1) eq $base;
        }

        # Atomic publication in the private owner-controlled directory.
        move_tree($stage,$dest);
        1;
    };
    if(!$ok) {my $e=$@; eval {close $fh if defined fileno($fh);my @s=lstat($stage);unlink($stage) if @s && $s[0]==$f[0] && $s[1]==$f[1] && !exists_path($dest);}; die $e;}
    return {sha=>$m->{payload_sha},meta_sha=>sha256_hex($raw),bytes=>(stat($dest))[7],created=>$m->{created},path=>$dest};
}

# A directory backup from RC5/RC6 may have lost its protected journal. Import
# establishes an integrity baseline now, never claims verification at creation.
sub orphan_backup_point {
    my ($p,$hash)=@_;
    require_no_unknown_writers({},$p) if $hash && !$fs_child;
    return owner_file_call(sub {orphan_backup_point($p,$hash)},1) if !$fs_child && $owner;
    my $b=sysop_backup_base();
    fail('not a Manager directory backup') unless $p =~ m{\A\Q$b\E/spider-\d{8}-\d{6}-[0-9a-f]{12}/spider\z};
    my @w=lstat(dirname($p)); my @s=lstat($p);
    fail('unsafe directory backup wrapper') unless @w && S_ISDIR($w[2]) && $w[4]==$owner && $w[5]==$group
        && ($w[2]&0777)==0700 && @s && S_ISDIR($s[2]) && (realpath($p)//'') eq $p;
    no_mounts($p);
    my $v={kind=>'orphan',path=>$p,workspace=>dirname($p),external=>1,updated=>$w[9]};
    if($hash) {
        $v->{sha}=manifest($p,':backup','.');
        verify_restore_point($v);
    }
    return $v;
}
sub autonomous_backup_points {
    if (!$fs_child && $owner) {
        my $b=sysop_backup_base(1); return () unless -d $b;
        my $dir=root_backup_open_dir($b);
        opendir my $dh,root_backup_fd_path($dir) or fail('cannot list private backups');
        my @names=sort grep {manager_zip_name($_)} readdir $dh; closedir $dh;
        my @p;
        for my $n (@names) {
            next unless root_private_zip("$b/$n");
            my $v=eval {zip_read_point("$b/$n")};push @p,$v if $v;
            print STDERR "Backup not offered ($n): $@" if !$v && $@;
        }
        my @legacy=eval {@{owner_file_call(sub {[autonomous_backup_points()]},1)}};
        print STDERR "Legacy backup list unavailable: $@" if $@;
        my %seen=map {$_->{path}=>1} @p;
        return (@p,grep {!$seen{$_->{path}}++} @legacy);
    }
    my $b=sysop_backup_base(1); return () unless -d $b;
    opendir my $dh,$b or fail('cannot list SYSOP backups');
    my @names=sort grep {manager_zip_name($_) || /\Aspider-\d{8}-\d{6}-[0-9a-f]{12}\z/} readdir $dh;
    closedir $dh; my @p;
    for my $n (@names) {
        my @st=lstat("$b/$n");
        next if $fs_child && manager_zip_name($n) && @st && $st[4]==0 && ($st[2]&0777)==0600;
        my $v=eval {manager_zip_name($n)?zip_read_point("$b/$n"):orphan_backup_point("$b/$n/spider",0)};
        push @p,$v if $v;
        print STDERR "Backup not offered ($n): $@" if !$v && $@;
    }
    return @p;
}

# Synthetic same-filesystem probe; never read or write the running tree.
# Use the same credentials and manifest implementation as the real copy.
# A failure occurs before STOPPING, without a service rollback.
sub rsync_copy_preflight {
    my ($normalized) = @_;
    return owner_file_call(sub {rsync_copy_preflight($normalized)}, $normalized?1:0)
        if !$fs_child && ($home_fs || ($normalized && $owner));
    require File::Temp;
    my $parent = "$work/".($fs_child?'tmp-owner':'tmp-root');
    my @st = lstat($parent);
    fail('unsafe rsync probe directory') unless @st && S_ISDIR($st[2])
        && $st[4] == $> && !($st[2]&0077);
    my $tmp = File::Temp::tempdir('rsync-preflight-XXXXXX', DIR=>$parent, CLEANUP=>0);
    my ($a,$b,$c) = ("$tmp/source","$tmp/relative","$tmp/full");
    my $ok = eval {
        my $window = rsync_modify_window();
        print "RSYNC PREFLIGHT $window uid=$> gid=".(0+$))."\n";
        for my $p ($a,$b,$c,(map {"$a/$_"} @persistent),"$a/local_data/sub") {
            mkdir($p,0700) or fail("rsync probe mkdir $p: $!");
        }
        write_file("$a/local/test", "DXSpider synthetic copy preflight\n");
        write_file("$a/scripts/startup", "synthetic\n");
        link("$a/local/test","$a/local_data/hardlink") or fail("rsync probe hardlink: $!");
        symlink('../local/test',"$a/local_data/symlink") or fail("rsync probe symlink: $!");
        chmod(02775,"$a/local","$a/local_data") == 2 or fail('rsync probe SGID');
        chmod(0750,"$a/scripts/startup") == 1 or fail('rsync probe executable mode');
        # Optional metadata fixtures; a filesystem without ACL/xattr support is
        # not rejected solely for missing optional test facilities.
        for my $spec (['setfacl','-m','u:0:r--'],['setfattr','-n','user.dxs_probe','-v','dxs']) {
            my ($tool,@args) = @$spec;
            if (find_tool($tool)) {
                my ($supported) = capture_status($tool,@args,"$a/local/test");
                print "RSYNC PREFLIGHT $tool fixture ".($supported?'enabled':'unavailable')."\n";
            } else { print "RSYNC PREFLIGHT $tool fixture unavailable\n"; }
        }
        run('touch','-h','-m','-d','@946684800.123456789',
            "$a/local/test","$a/local_data/symlink","$a/scripts/startup","$a/local_data/sub",
            (map {"$a/$_"} @persistent),$a);
        my @map = $normalized ? (':normalized-owners') : ();
        my @args = ('--numeric-ids',($normalized?("--chown=$owner:$group"):()),$window);
        my $before = manifest($a,'.');
        my $expected = manifest($a,@map,@persistent);
        my $whole = manifest($a,@map,'.');
        my @relative = ('--',map("$a/./$_",@persistent),"$b/");
        run('rsync','-aHAXR',@args,@relative);
        fail('rsync preflight relative copy manifest mismatch') unless manifest($b,@persistent) eq $expected;
        my $diff = capture('rsync','-aHAXRnic','--delete',@args,@relative);
        fail("rsync preflight relative verification mismatch: $diff") if length $diff;
        if ($normalized) {
            my @root_args = (@args,'--exclude=*','--',"$a/","$b/");
            run('rsync','-dptAX',@root_args);
            my $root_diff = capture('rsync','-dptAXnic',@root_args);
            fail("rsync preflight root verification mismatch: $root_diff") if length $root_diff;
            fail('rsync preflight root copy manifest mismatch') unless manifest($b,'.') eq $whole;
        }
        # Also exercise the full-tree copy shape used by backup/restore.
        my @full = ('--',"$a/","$c/");
        run('rsync','-aHAX',@args,@full);
        fail('rsync preflight full copy manifest mismatch') unless manifest($c,'.') eq $whole;
        $diff = capture('rsync','-aHAXnic','--delete',@args,@full);
        fail("rsync preflight full verification mismatch: $diff") if length $diff;
        fail('rsync preflight source changed') unless manifest($a,'.') eq $before;
        1;
    };
    my $error = $@;
    my $cleanup;
    remove_tree($tmp,{safe=>1,error=>\$cleanup});
    fail('rsync preflight scratch cleanup failed') if ($cleanup && @$cleanup) || exists_path($tmp);
    die $error unless $ok;
    print "RSYNC PREFLIGHT PASS (strict PAX SHA-256 and independent rsync verification)\n";
    return 1;
}

sub copy_backup {
    if ($home_fs && !$fs_child) {
        my @args = @_;
        return owner_file_call(sub {copy_backup(@args)});
    }
    my ($src, $dst) = @_;
    my $sha = manifest($src, ':backup', '.');
    fail('backup target already exists') if exists_path($dst);
    mkdir($dst, 0700) or fail("backup mkdir $dst: $!");
    run('rsync', '-aHAX', '--numeric-ids', rsync_modify_window(), backup_filters(), '--', "$src/",
        "$dst/");
    for my $p (@backup_empty) {
        my $d = "$dst/$p";
        next unless -d $d && !-l $d;
        opendir my $dh, $d or fail("backup dir $d: $!");
        my @children = grep {$_ ne '.' && $_ ne '..'} readdir $dh;
        closedir $dh;
        fail("excluded backup contents present: $p") if @children;
    }
    fail('backup mismatch') unless manifest($dst, ':backup', '.') eq $sha && manifest($src,
        ':backup',
        '.') eq $sha;
    my $diff = capture('rsync', '-aHAXnic', '--numeric-ids', rsync_modify_window(), '--delete',
        backup_filters(), '--', "$src/", "$dst/");
    fail("backup metadata mismatch: $diff") if length $diff;
    return $sha;
}

sub remove_candidate_part {
    my ($p, $committed_old) = @_;
    if ($committed_old) {
        # Only called after durable COMMITTED intent and identity/mount checks.
        # File::Path safe=>1 skips read-only Git objects even when unlink is
        # permitted by their parent. GNU rm unlinks without chmod (including
        # hardlinked objects) and does not follow symlinks or cross filesystems.
        run('rm', '-rf', '--one-file-system', '--', $p);
        fail("remove $p failed: tree remains") if exists_path($p);
        return;
    }
    if (-l $p || (-e $p && !-d $p)) {
        unlink $p or fail("unlink $p: $!")
    }  elsif (-d $p) {
        my $err;
        remove_tree($p, {safe => 1, error => \$err});
        fail("remove $p failed: ".$json->encode($err // [])) if ($err && @$err) || exists_path($p)
    }
}

sub copy_persistent {
    if ($home_fs && !$fs_child) {
        my @args = @_;
        return owner_file_call(sub {copy_persistent(@args)});
    }
    my ($a, $b) = @_;
    my $before = manifest($a, @persistent);
    for my $p (@persistent) {
        fail("unsafe source $p") unless -d "$a/$p" && !-l "$a/$p";
        remove_candidate_part("$b/$p")
    }
    inject('copy');
    run('cp', '-a', '--preserve=all', '--', map("$a/$_", @persistent), $b);
    my $after = manifest($a, @persistent);
    my $new = manifest($b, @persistent);
    fail('persistent SHA-256 mismatch') unless $before eq $after && $after eq $new;
    # Independent rsync metadata/content comparison; -R preserves relative paths
    # across the six roots, and -H validates hardlinks within the copy set.
    my $diff = capture('rsync', '-aHAXRnic', rsync_modify_window(), '--delete', '--', map("$a/./$_",
        @persistent), "$b/");
    fail("metadata or content mismatch: $diff") if length $diff;
    return $new;
}

# Normalization is never performed in the running tree. Carry data through a
# non-root worker, verify contents/metadata apart from the explicitly approved
# UID/GID mapping, then apply a non-widening permission policy to the candidate.
sub normalization_audit {
    my ($tree, $strict, $allow_root_mount, $backup_only) = @_;
    if (!$fs_child && $owner) {
        return owner_file_call(sub {normalization_audit($tree, $strict, $allow_root_mount, $backup_only)}, 1);
    }
    my $vanished = 0;
    no_mounts($tree,$allow_root_mount);
    my (%counts, %modes, @bad, @blocked);
    my $total = 0;
    my $not_preservable = 0;
    my %groups = map {$_ => 1} split /\s+/, $);
    my $dev = (stat($tree))[0];
    my %links;
    my %reserved=map {("$tree/$_",1)} ($allow_root_mount ? backup_reserved($tree):());
    # The ZIP includes excluded directories themselves, but not their children.
    # Use the same path spelling and pruning rule as the archive inventory.
    my $prune = $backup_only ? backup_prune($tree) : undef;
    my $start = $backup_only ? "$tree/." : $tree;
    $reserved{"$tree/./$_"}=1 for $backup_only ? backup_reserved($tree) : ();
    walk($start, sub {
        my ($path, $st) = @_;
        return if $reserved{$path};
        if (!$strict && !exists_path($path)) { ++$vanished; return; }
        ++$total;
        ++$counts{"$st->[4]:$st->[5]"};
        ++$modes{sprintf('%04o', $st->[2]&07777)};
        ++$not_preservable if $owner && ($st->[4] != $owner || !$groups{$st->[5]});
        if ($st->[4] != $owner || $st->[5] != $group) {
            push @bad, {path => $path, uid => $st->[4], gid => $st->[5],
                mode => sprintf('%04o', $st->[2]&07777)};
        }
        if (S_ISDIR($st->[2])) {
            push @blocked, "unreadable/unsearchable directory: $path" unless -r $path && -x $path;
        } elsif (S_ISREG($st->[2])) {
            push @blocked, "unreadable file: $path" unless -r $path;
            push @blocked, "privileged executable requires review: $path" if $st->[2]&06000;
        }
        if (!S_ISDIR($st->[2]) && $st->[3] > 1) {
            my $key = "$st->[0]:$st->[1]";
            $links{$key}[0]++;
            $links{$key}[1] = $st->[3];
        }
    }, $dev, $strict ? undef : \$vanished, $backup_only ? $prune :
        keys(%reserved) ? sub {$reserved{$_[0]}} : undef);
    if (grep {$_->[0] != $_->[1]} values %links) {
        if ($strict || !$vanished) { push @blocked, 'hardlink outside installation'; }
        else { print "NOTICE: transient entries; hardlinks will be checked again after stop.\n"; }
    }
    print "NOTICE: $vanished transient entries disappeared; strict inventory after stop.\n" if $vanished;
    print ($backup_only ? "BACKUP AUDIT" : "NORMALIZATION AUDIT");
    print " entries=$total different=", scalar(@bad), "\n";
    print '  ', $_, ': ', $counts{$_}, "\n" for sort keys %counts;
    print '  MODE ', $_, ': ', $modes{$_}, "\n" for sort keys %modes;
    print '  DIFFERENT ', $json->encode($_), "\n" for @bad;
    print '  BLOCK ', json_log_string($_), "\n" for @blocked;
    return {total => $total, counts => \%counts, different => scalar(@bad),
        modes => \%modes, not_preservable => $not_preservable, blocked => scalar(@blocked)};
}

sub normalization_preflight {
    my ($tree, $additional_backup, $strict, $allow_root_mount) = @_;
    if (!$owner) {
        my $reason = '';
        fail("root-run normalization requires a root-only target group ($reason)")
            unless private_sysop_group($tree, 0, $group, \$reason, 1);
    }
    my $audit = normalization_audit($tree, $strict, $allow_root_mount);
    fail('normalization blocked; review ownership and access audit in log') if $audit->{blocked};
    # The legacy fixture copies a directory rather than streaming a ZIP, so
    # it still requires reproducible numeric ownership on its destination.
    if ($additional_backup) {
        if ($fixture) {
            fail('exact directory backup cannot be preserved by non-root worker') if $audit->{not_preservable};
        } else {
            backup_preflight($tree, $strict, $allow_root_mount);
        }
    }
    return $audit;
}

# PAX records numeric source ownership without having to chown source files
# or create a replica with those IDs. Keep all other safety checks in force.
sub backup_preflight {
    my ($tree, $strict, $allow_root_mount) = @_;
    if (!$owner) {
        my $reason = '';
        fail("root-run backup requires a root-only target group ($reason)")
            unless private_sysop_group($tree, 0, $group, \$reason, 1);
    }
    my $audit = normalization_audit($tree, $strict, $allow_root_mount, 1);
    fail('backup blocked; review access and safety audit in log') if $audit->{blocked};
    print "NOTICE: mixed ownership will be recorded in PAX; original ownership is not changed.\n"
        if $audit->{different};
    return $audit;
}

sub candidate_mode {
    my ($mode, $fresh) = @_;
    # Existing data, credentials, ACL masks and Git metadata must never acquire
    # additional access bits. Only directories receive SGID for group inheritance.
    my $bits = $mode&07777;
    if (S_ISDIR($mode)) {
        return 02775 if $fresh && $bits == 0755;
        return (02775 & $bits) | 02000;
    }
    my $limit = ($mode&0111) ? 0775 : 0664;
    return $limit if $fresh && ($bits == 0644 || $bits == 0755);
    return ($bits & $limit);
}

sub normalize_candidate_modes {
    my ($tree, $fresh_code) = @_;
    return owner_file_call(sub {normalize_candidate_modes($tree, $fresh_code)}, 1)
        if !$fs_child && $owner;
    no_mounts($tree);
    manifest($tree, '.');
    my @changes;
    walk($tree, sub {
        my ($path, $st) = @_;
        fail("candidate ownership mismatch: $path") unless $st->[4] == $owner && $st->[5] == $group;
        return if S_ISLNK($st->[2]);
        my $rel = substr($path, length($tree));
        my $fresh = $fresh_code
            && $rel !~ m{^/(?:\.git|local|local_data|local_cmd|filter|connect|scripts)(?:/|$)};
        return if $rel =~ m{^/\.git(?:/|$)}; # Git metadata permissions preserved
        my $mode = candidate_mode($st->[2], $fresh);
        return if $mode == ($st->[2]&07777);
        # Do not alter an extended ACL's effective mask. Keep its original mode.
        my ($ok, $listing) = capture_status('ls', '-ldn', '--color=never', '--', $path);
        fail("cannot inspect candidate ACL: $path") unless $ok;
        return if $listing =~ /\A.[rwxstST-]{9}\+/;
        fail("unknown candidate access method: $path")
            unless $listing =~ /\A.[rwxstST-]{9}(?: |\. )/;
        push @changes, [$path, $mode, @$st[0, 1, 3, 4, 5]];
    }, (stat($tree))[0]);
    for my $item (reverse @changes) {
        my ($path, $mode, @expected) = @$item;
        sysopen my $fh, $path, O_RDONLY|O_NOFOLLOW|O_NONBLOCK
            or fail("open candidate for permissions $path: $!");
        my @now = stat($fh);
        fail("candidate entry changed before permission assignment: $path") unless @now
            && (S_ISREG($now[2]) || S_ISDIR($now[2]))
            && join(':', @now[0, 1, 3, 4, 5]) eq join(':', @expected);
        chmod($mode, $fh) == 1 or fail("candidate mode $path: $!");
        close $fh or fail("close candidate $path: $!");
    }
    print 'NORMALIZATION candidate permissions changed=', scalar(@changes), "\n";
    return 1;
}

sub copy_normalized_persistent {
    my ($a, $b) = @_;
    return owner_file_call(sub {copy_normalized_persistent($a, $b)}, 1)
        if !$fs_child && $owner;
    my $before = manifest($a, @persistent);
    my $mapped = manifest($a, ':normalized-owners', @persistent);
    for my $part (@persistent) {
        fail("unsafe persistent source $part") unless -d "$a/$part" && !-l "$a/$part";
        remove_candidate_part("$b/$part");
    }
    inject('copy');
    my @args = ('--numeric-ids', "--chown=$owner:$group", rsync_modify_window(), '--',
        map("$a/./$_", @persistent), "$b/");
    run('rsync', '-aHAXR', @args);
    fail('source persistence changed during normalized copy') unless manifest($a, @persistent) eq $before;
    fail('normalized copy content or metadata mismatch') unless manifest($b, @persistent) eq $mapped;
    my $diff = capture('rsync', '-aHAXRnic', '--delete', @args);
    fail("normalized rsync verification mismatch: $diff") if length $diff;
    # Preserve the old tree's root access mode and ACL; do not transfer any
    # of its nonpersistent entries. rsync -d operates on this directory only.
    my @root_args = ('--numeric-ids', "--chown=$owner:$group",
        rsync_modify_window(), '--exclude=*', '--', "$a/", "$b/");
    run('rsync', '-dptAX', @root_args);
    my $root_diff = capture('rsync', '-dptAXnic', @root_args);
    fail("candidate root metadata mismatch: $root_diff") if length $root_diff;
    my @src = stat($a);
    my @dst = stat($b);
    fail('candidate root access metadata mismatch') unless @src && @dst
        && ($src[2]&07777) == ($dst[2]&07777) && $dst[4] == $owner && $dst[5] == $group;
    return {source_sha => $before, candidate_sha => $mapped};
}

sub copy_normalized_restore {
    my ($source, $dest, $sha) = @_;
    return owner_file_call(sub {copy_normalized_restore($source, $dest, $sha)}, 1)
        if !$fs_child && $owner;
    fail('restore candidate already exists') if exists_path($dest);
    fail('restore point changed') unless manifest($source, '.') eq $sha;
    my $mapped = manifest($source, ':normalized-owners', '.');
    mkdir($dest, 0700) or fail("restore candidate directory: $!");
    my @args = ('--numeric-ids', "--chown=$owner:$group", rsync_modify_window(), '--',
        "$source/", "$dest/");
    run('rsync', '-aHAX', @args);
    fail('normalized restore copy mismatch') unless manifest($dest, '.') eq $mapped
        && manifest($source, '.') eq $sha;
    my $diff = capture('rsync', '-aHAXnic', '--delete', @args);
    fail("normalized restore metadata mismatch: $diff") if length $diff;
    my $content = manifest($dest, ':normalized-mode', '.');
    normalize_candidate_modes($dest, 0);
    fail('restore content changed during permission normalization')
        unless manifest($dest, ':normalized-mode', '.') eq $content;
    return manifest($dest, '.');
}

# Probe the actual engine, not its version string or mere presence.
# Only a private synthetic database is used for write tests.
# Older JSON::PP defaults reject top-level strings. Only log strings use
# this separate encoder; never change the journal encoder/decoder policy.
sub json_log_string {
    my ($value)=@_;
    fail('invalid JSON log string') unless defined($value) && !ref($value);
    return JSON::PP->new->ascii->allow_nonref(1)->encode("$value");
}
sub sqlite_command {
    my ($engine,$db,$sql,$ro)=@_;
    if ($engine eq 'cli') {
        my $cli=find_tool('sqlite3') or fail('SQLite CLI disappeared');
        return ($cli,'-batch','-bail','-init','/dev/null',($ro?('-readonly'):()),$db,$sql);
    }
    fail('unknown SQLite engine') unless $engine eq 'dbi';
    return ($^X,'-MDBI','-MDBD::SQLite','-e',
        'my ($p,$sql,$ro)=@ARGV; my $h=DBI->connect("dbi:SQLite:dbname=$p","","",{RaiseError=>1,PrintError=>0,sqlite_open_flags=>($ro?1:6)}); if ($sql =~ /\A(?:SELECT|PRAGMA)\b/i) {my $r=$h->selectcol_arrayref($sql); print join("\n",@$r),"\n";} else { my $ok=eval {$h->do($sql);1}; if (!$ok) {my $err=$@; my $code=$h->err||0; if ($ro && ($code & 255)==8) {print STDERR $err; $h->disconnect; exit 1;} die $err;} } $h->disconnect or die "SQLite disconnect failed\n";',
        $db,$sql,$ro?1:0);
}
sub sqlite_exec {
    my ($seconds,@cmd)=@_;
    my @exec=('timeout',"$seconds",@cmd);
    open my $h,'-|',@exec or fail("exec SQLite timeout: $!");
    binmode $h;
    local $/;
    my $out=<$h>//'';
    close $h;
    my $status=$?;
    return ($status,$out);
}
sub sqlite_status_description {
    my ($s,$limit)=@_;
    return 'wait failed' if $s == -1;
    return 'signal '.($s & 127) if $s & 127;
    my $code=$s >> 8;
    return "timeout after ${limit}s (exit 124)" if $code==124;
    return "exit $code";
}
sub sqlite_probe_engine {
    my ($engine,$db)=@_;
    my ($status,$out);
    my @operations=(
        ['CREATE TABLE dxs_probe (n INTEGER);',0,''],
        ['INSERT INTO dxs_probe VALUES (7);',0,''],
        ['PRAGMA integrity_check;',1,"ok\n"],
        ['SELECT n FROM dxs_probe;',1,"7\n"],
    );
    for my $op (@operations) {
        ($status,$out)=sqlite_exec(20,sqlite_command($engine,$db,$op->[0],$op->[1]));
        fail("SQLite $engine probe $op->[0]: ".sqlite_status_description($status,20)) if $status;
        fail("SQLite $engine probe unexpected result for $op->[0]") unless $out eq $op->[2];
    }
    my $before=sha256_hex(read_file($db));
    print "SQLITE PROBE $engine: expecting read-only write rejection on synthetic database\n";
    ($status,$out)=sqlite_exec(20,sqlite_command($engine,$db,'INSERT INTO dxs_probe VALUES (8);',1));
    # CLI exits 1 on an SQL error; DBI explicitly exits 1 on SQLITE_READONLY.
    # A timeout/signal/exec failure is never accepted as a read-only rejection.
    fail("SQLite $engine probe did not reject writing safely: ".sqlite_status_description($status,20))
        unless $status == (1 << 8);
    fail("SQLite $engine probe database changed on read-only connection") unless sha256_hex(read_file($db)) eq $before;
    ($status,$out)=sqlite_exec(20,sqlite_command($engine,$db,'SELECT n FROM dxs_probe;',1));
    fail("SQLite $engine probe read-back failed") if $status || $out ne "7\n";
    return 1;
}
sub sqlite_engine {
    require File::Temp;
    my $tmp=File::Temp::tempdir('sqlite-preflight-XXXXXX',DIR=>$work,CLEANUP=>0);
    my $selected='';
    my @engines;
    push @engines,'cli' if find_tool('sqlite3');
    my ($status)=sqlite_exec(20,$^X,'-e','exit(eval {require DBI; require DBD::SQLite; 1}?0:1)');
    push @engines,'dbi' unless $status;
    for my $engine (@engines) {
        my $ok=eval {sqlite_probe_engine($engine,"$tmp/$engine.db");1};
        if ($ok) { $selected=$engine; last; }
        my $err=$@; $err =~ s/[\r\n]+/ /g;
        print "SQLITE PROBE $engine REJECTED: $err\n";
    }
    my $cleanup;
    remove_tree($tmp,{safe=>1,error=>\$cleanup});
    fail('SQLite probe scratch cleanup failed') if ($cleanup && @$cleanup) || exists_path($tmp);
    print $selected ? "SQLITE PREFLIGHT PASS engine=$selected uid=$> gid=".(0+$))."\n"
                    : "SQLITE PREFLIGHT FAIL: no verified read-only engine\n";
    return $selected;
}
# Exercise the real copy/integrity/logging path before stopping any service.
# Only the private synthetic tree is inspected by SQLite; no live DB is opened.
sub sqlite_preflight_copy {
    my ($engine)=@_;
    require File::Temp;
    my $tmp=File::Temp::tempdir('sqlite-copy-preflight-XXXXXX',DIR=>$work,CLEANUP=>0);
    my $ok=eval {
        for my $p (@persistent) {
            mkdir("$tmp/$p",0700) or fail("SQLite preflight directory $p: $!");
        }
        my $file="$tmp/local_data/dxs probe.db";
        sqlite_probe_engine($engine,$file);
        my @seen=@{inventory_sizes($tmp,1,1,@persistent)->{dbs}};
        fail('SQLite copy preflight fixture not detected') unless @seen==1 && $seen[0] eq $file;
        my $sha=sha256_hex(read_file($file));
        sqlite_check($tmp,$engine,"$tmp/sqlite-check");
        fail('SQLite preflight source changed') unless sha256_hex(read_file($file)) eq $sha;
        1;
    };
    my $err=$@;
    my $cleanup;
    remove_tree($tmp,{safe=>1,error=>\$cleanup});
    fail('SQLite copy preflight scratch cleanup failed') if ($cleanup && @$cleanup) || exists_path($tmp);
    die $err unless $ok;
    print "SQLITE COPY PREFLIGHT PASS engine=$engine uid=$> gid=".(0+$))."\n";
    return 1;
}
sub sqlite_preflight {
    my ($tree)=@_;
    return owner_file_call(sub {sqlite_preflight($tree)}) if $home_fs && !$fs_child;
    # Live inventory is an estimate; do not open real DBs using SQLite here.
    my @db=@{inventory_sizes($tree,0,1,@persistent)->{dbs}};
    return print "SQLITE PREFLIGHT: no database signatures observed\n" unless @db;
    my $engine=sqlite_engine();
    fail('SQLite preflight: no verified read-only engine') unless $engine || $fixture;
    sqlite_preflight_copy($engine) if $engine;
    return 1;
}
sub sqlite_integrity_output {
    my ($engine,$db,$label)=@_;
    my ($status,$out)=sqlite_exec(900,sqlite_command($engine,$db,'PRAGMA integrity_check;',1));
    fail("SQLite integrity command failed: engine=$engine database=$label operation=PRAGMA integrity_check ".sqlite_status_description($status,900)) if $status;
    return $out;
}

sub sqlite_check {
    if ($home_fs && !$fs_child) {
        my @args = @_;
        return owner_file_call(sub {sqlite_check(@args)});
    }
    my ($tree,$verified_engine,$scratch_dir) = @_;
    my @db = @{inventory_sizes($tree, 1, 1, @persistent)->{dbs}};
    return print "SQLITE: no database signatures found\n" unless @db;
    my $engine = defined($verified_engine) ? $verified_engine : sqlite_engine();
    if (!$engine) {
        print "SQLITE: ".scalar(@db)." database(s); integrity check unavailable (no verified read-only SQLite engine)\n";
        fail('SQLite integrity engine unavailable') unless $fixture;
        return
    }
    my $dir = defined($scratch_dir) ? $scratch_dir : "$work/sqlite-check";
    mkdir($dir, 0700) or fail('SQLite scratch directory');
    my $n = 0;
    for my $db (@db) {
        my $d = "$dir/".(++$n);
        mkdir($d, 0700) or fail('SQLite scratch subdirectory');
        my ($sb, $sn) = (8192, 2);
        my @copy;
        for my $suffix ('', '-wal', '-shm', '-journal') {
            my $p = "$db$suffix";
            next unless exists_path($p);
            my @st = lstat($p);
            fail("unsafe SQLite auxiliary $p") unless @st && S_ISREG($st[2]);
            $sb += entry_bytes(\@st);
            ++$sn;
            push @copy, [$p, "$d/db$suffix"];
        }
        my ($mb, $mn) = capacity_margin($sb, $sn);
        capacity_check($sb+$mb, $sn+$mn, 1);
        run('cp', '-a', '--', @$_) for @copy;
        # Only this disposable copy is opened. WAL/SHM and rollback journals in
        # the original and candidate are never removed or altered by SQLite checks.
        my $out = sqlite_integrity_output($engine,"$d/db",json_log_string(substr($db,length($tree)+1)));
        fail('SQLite integrity_check failed for '.json_log_string(substr($db, length($tree)+1)))
            unless $out eq "ok\n";
        print 'SQLITE OK ', json_log_string(substr($db, length($tree)+1)), " engine=$engine\n";
        remove_candidate_part($d);
        sync_dir($dir);
    }

    # Successful scratch copies were removed individually; a failed check
    # throws before removal and retains its own scratch for diagnosis.
    rmdir($dir) or fail("remove empty SQLite scratch $dir: $!");
    sync_dir($work);
}

sub sync_tree {
    if ($home_fs && !$fs_child) {
        my @args = @_;
        return owner_file_call(sub {sync_tree(@args)});
    }
    my ($p) = @_;
    run('sync', '-f', $p);
    sync_dir($p);
}

# ==========================================================================
# 05. Linux process and systemd inventory
# ==========================================================================

sub proc_info {
    my ($pid) = @_;
    return undef unless defined($pid) && $pid =~ /\A[1-9]\d*\z/;
    my $s = optional_read("/proc/$pid/stat");
    return undef unless $s =~ /^\d+ \(.*\) ([A-Z]) (.*)$/s && $1 ne 'Z';
    my @f = split /\s+/, $2;
    return undef unless @f>18;
    my $st = $f[18];
    my @argv = split /\0/, optional_read("/proc/$pid/cmdline");
    my $cwd = readlink("/proc/$pid/cwd")//'';
    my $status = optional_read("/proc/$pid/status");
    my ($ruid, $uid) = $status =~ /^Uid:\s*(\d+)\s+(\d+)/m;
    my ($rgid, $gid) = $status =~ /^Gid:\s*(\d+)\s+(\d+)/m;
    return undef unless defined($uid) && defined($gid);
    my $cg = optional_read("/proc/$pid/cgroup");
    my $again = optional_read("/proc/$pid/stat");
    return undef unless $again =~ /^\d+ \(.*\) ([A-Z]) (.*)$/s && $1 ne 'Z';
    my @again = split /\s+/, $2;
    return undef unless @again>18 && $again[18] eq $st;
    return {pid => 0+$pid, start => $st, cwd => $cwd, uid => 0+$uid, gid => 0+$gid, ruid => 0+$ruid,
        rgid => 0+$rgid, ppid => 0+$f[0], session => 0+$f[2], tty_nr => 0+$f[3], argv => \@argv,
        cgroup => $cg};
}

sub all_pids {
    opendir my $d, '/proc' or fail('cannot inspect proc');
    my @p = grep {/^[1-9]\d*$/} readdir $d;
    closedir $d;
    return @p
}

sub process_references {
    my ($p, @trees) = @_;
    my $pid = $p->{pid};
    my $matches = sub{
        my ($v) = @_;
        $v =~ s/ \(deleted\)$//;
        return scalar grep {under($v, $_)} @trees
    };
    # cwd and arbitrary argv are not evidence of a writer. Keep explicit
    # service discovery even for a Perl service with no writable descriptor yet.
    for my $tree (@trees) {
        for my $role (qw(spider web admin)) {
            return "service-$role" if observed_process_role($p, $tree, $role);
        }
        # Preserve detection of nonstandard manual cluster launch arguments.
        return 'service-spider' if manual_candidate($p) && $matches->($p->{cwd});
    }
    my $exe = readlink("/proc/$pid/exe")//'';
    return 'exe' if $matches->($exe);
    if (opendir(my $dh, "/proc/$pid/fd")) {
        my @fds = grep {/^[0-9]+$/} readdir $dh;
        closedir $dh;
        for my $fd (@fds) {
            my $path = "/proc/$pid/fd/$fd";
            my $v = readlink($path)//'';
            next unless $matches->($v);
            my $info = optional_read("/proc/$pid/fdinfo/$fd");
            my ($flags) = $info =~ /^flags:\s+([0-7]+)\s*$/m;
            # Ignore vanished or reused descriptors, not an unreadable live one.
            next unless (readlink($path)//'') eq $v;
            return "fd-mode-unavailable:$fd" unless defined $flags;
            my $mode = oct($flags) & O_ACCMODE;
            return "write-fd:$fd" if $mode == O_WRONLY || $mode == O_RDWR;
        }
    } elsif (!$fixture && @{$p->{argv}}) {
        my $now = proc_info($pid);
        return 'fd-inspection-unavailable' if $now && $now->{start} eq $p->{start}
    }
    # Private mappings and read-only shared mappings cannot write back to disk.
    # A writable shared mapping may outlive the descriptor that created it.
    for my $line (split /\n/, optional_read("/proc/$pid/maps")) {
        my @f = split /\s+/, $line, 6;
        return 'write-shared-mapping' if @f == 6 && $f[1] =~ /^.w.s$/ && $matches->($f[5]);
    }
    return '';
}

sub unknown_writers {
    my ($known, @trees) = @_;
    my @out;
    for my $pid (all_pids()) {
        next if $pid == $$;
        my $p = proc_info($pid) or next;
        next if defined($known->{$pid}) && $known->{$pid} eq $p->{start};
        my $why = process_references($p, @trees);
        push @out, [$pid, $why] if $why
    }
    return @out;
}

sub require_no_unknown_writers {
    my ($known, @trees) = @_;
    my @p = unknown_writers($known, @trees);
    fail('unmanaged/unknown process references installation: '.join(',',
        map {"$_->[0]:$_->[1]"} @p))
        if @p
}

sub unit_info {
    my ($r, $name) = @_;
    my $u = $name//$units{$r};
    my ($ok, $out) = capture_status('timeout', readiness_command_timeout(10), 'systemctl', 'show', $u, '--no-pager',
        '--property=Id,LoadState,ActiveState,SubState,MainPID,ControlGroup,FragmentPath,ExecStart,WorkingDirectory,User,Group,NeedDaemonReload,KillMode,InvocationID,Type,Result,ActiveEnterTimestampMonotonic');
    my %h = map {split /=/, $_, 2} grep {/=/} split /\n/, $out;
    # A missing unit may produce a nonzero status on some systemd releases.
    # Accept only explicit, complete not-found/inactive/zero-PID evidence.
    $h{ok} = ($ok || (($h{LoadState}//'') eq 'not-found' && ($h{ActiveState}//'') eq 'inactive'
        && defined($h{MainPID}) && $h{MainPID} eq '0'))?1:0;
    $h{name} = $u;
    # systemd aliases have the same canonical Id and cgroup. Do not treat
    # aliases as different service processes or stop a guessed name.
    $h{name} = $h{Id} if ($h{Id}//'') =~  /\A[A-Za-z0-9_][A-Za-z0-9_.@-]*\.service\z/;
    my $pid = $h{MainPID}//0;
    my $p = proc_info($pid);
    my $cg = $h{ControlGroup}//'';
    my $assoc = under($h{WorkingDirectory}//'', $root)
        || ($h{ExecStart}//'') =~  /(?:^|[\s=;])\Q$root\E\//;
    # The reference installer uses /spider as an alias to the physical tree.
    # Resolve that exact alias, not an arbitrary text match or another node.
    if (!$assoc && ((realpath('/spider')//'') eq $root || ($j && ($j->{state}//'') eq 'ROLLING_BACK'
        && !exists_path($root) && -l '/spider' && (readlink('/spider')//'') eq $root))) {
        $assoc=under($h{WorkingDirectory}//'', '/spider') || ($h{ExecStart}//'') =~ m{(?:^|[\s=;])/spider/};
    }
    $h{associated} = $assoc?1:0;
    my $uid_ok = 0;
    my $gid_ok = 0;
    if ($p) {
        my $u = $h{User} || 'root';
        my @pw = getpwnam($u);
        @pw = getpwuid($u) if $u =~ /^\d+$/;
        my $uid = $u =~ /^\d+$/?0+$u:$pw[2];
        my $g = $h{Group}//'';
        my $gid = length($g)?($g =~ /^\d+$/?0+$g:(getgrnam($g))[2]):$pw[3];
        $uid_ok = defined($uid) && $uid == $p->{uid};
        $gid_ok = defined($gid) && $gid == $p->{gid};
    }
    my $alias = (realpath('/spider')//'') eq $root;
    my $process_assoc = $p && ($systemd_fixture
        ? (under($p->{cwd}, $root) || grep {under($_, $root)} @{$p->{argv}})
        : observed_process_role($p, $root, $r));
    $h{confirmed} = (
        $assoc && $p && $uid_ok && $gid_ok && $process_assoc
        && ($h{SubState}//'') eq 'running'
        && length($cg)
        && $p->{cgroup} =~ /(?:^|\n)[^\n]*?:\Q$cg\E(?:\n|\/|$)/
        && $cg =~ m{/\Q$h{name}\E$}
    ) ? 1 : 0;
    $h{pid_start} = $p->{start} if $p;
    if (($h{LoadState}//'') eq 'loaded') {
        my ($c, $raw) = capture_status('timeout', readiness_command_timeout(10), 'systemctl', 'cat', $u, '--no-pager');
        $h{unit_sha} = sha256_hex($raw) if $c && length $raw;
    }
    return \%h;
}

# Discover named units independent of their filenames. Only direct invocations
# of the three upstream entry points are recognized; wrappers are never guessed.

sub service_entry_points {
    my ($v) = @_;
    my $exec = $v->{ExecStart}//'';
    # systemctl show represents ExecStart as a record containing path and
    # argv[]. Recognize only one record with a direct script or Perl exec.
    # Never classify an echo, shell wrapper, argument reference, or hook.
    return () unless $exec =~  /\A\{\s*path=(\S+)\s*;\s*argv\[\]=(.*?)\s*;[^{}]*\}\s*\z/;
    my ($path, $argv) = ($1, $2);
    my @args = split /\s+/, $argv;
    return () unless @args && $args[0] eq $path;
    my $entry;
    if ($path =~ m{\A/(?:usr/)?bin/perl(?:[0-9.]+)?\z}) {
        shift @args;
        shift @args if @args && $args[0] eq '-w';
        return () unless @args == 1;
        $entry = $args[0];
    } else {
        # The historical DXSpider service has ExecStart=/spider/perl/cluster.pl > /dev/null.
        # systemd passes these two tokens as literal arguments, not shell redirection.
        # Recognize this exact upstream form only for a direct cluster.pl invocation.
        my $historical = @args == 3 && $path =~ m{/perl/cluster\.pl\z}
            && $args[1] eq '>' && $args[2] eq '/dev/null';
        return () unless @args == 1 || $historical;
        $entry = $path;
    }
    return () unless $entry =~ m{\A(/[A-Za-z0-9_./-]+?)/(perl/cluster\.pl|dxweb/start\.pl|dxweb-admin/admin\.pl)\z};
    my ($tree, $rel) = ($1, $2);
    return () if $tree =~ m{(?:^|/)\.\.?(/|$)|//};
    my $r = $rel eq 'perl/cluster.pl'?'spider':$rel eq 'dxweb/start.pl'?'web':'admin';
    return ([$tree, $r]);
}

# An unclassified unit that refers to a selected tree is a blocker, not a
# candidate for automatic control. This includes shell wrappers and arguments.

sub service_references_tree {
    my ($v) = @_;
    my $cwd = $v->{WorkingDirectory}//'';
    my @trees = ($root);
    push @trees, '/spider' if (realpath('/spider')//'') eq $root;
    for my $tree (@trees) {
        return 1 if under($cwd,$tree) || ($v->{ExecStart}//'') =~ m{(?:^|[\s=;"'])\Q$tree\E(?:/|[\s;"']|$)};
    }
    return 0;
}

sub service_catalogue {
    my %names;
    my ($files_ok, $files) = capture_status('timeout', '15', 'systemctl', 'list-unit-files',
        '--type=service', '--no-legend', '--no-pager');
    my ($loaded_ok, $loaded) = capture_status('timeout', '15', 'systemctl', 'list-units', '--all',
        '--type=service', '--plain', '--no-legend', '--no-pager');
    return (0, []) unless $files_ok && $loaded_ok;
    for my $line (split /\n/, $files."\n".$loaded) {
        my ($n) = $line =~  /^\s*([A-Za-z0-9_][A-Za-z0-9_.@-]*\.service)\s/;
        next unless defined($n) && $n !~ /@\.service$/;
        $names{$n} = 1;
    }
    my @names = sort keys %names;
    my @records;
    while (@names) {
        my @batch = splice(@names, 0, 40);
        my ($ok, $raw) = capture_status('timeout', '30', 'systemctl', 'show', '--no-pager',
            '--property=Id,Names,LoadState,ExecStart,WorkingDirectory', @batch);
        # Unknown/masked units can make show exit nonzero. Require an explicit
        # record for each requested name, or block instead of missing a writer.
        my %ids;
        for my $block (split /\n\s*\n/, $raw) {
            my %v = map {split /=/, $_, 2} grep {/=/} split /\n/, $block;
            next unless ($v{Id}//'') =~  /\A[A-Za-z0-9_][A-Za-z0-9_.@-]*\.service\z/;
            $ids{$_} = 1 for ($v{Id}, split /\s+/, $v{Names}//'');
            push @records, \%v if ($v{LoadState}//'') eq 'loaded';
        }
        # Aliases may resolve to a different Id. A successful show is required
        # in live mode; not-found/masked entries must not be acted on.
        return (0, []) if grep {!$ids{$_}} @batch;
    }
    return (1, \@records);
}

sub selected_service_role {
    my ($v) = @_;
    my %r;
    for my $m (service_entry_points($v)) {
        my ($tree, $role) = @$m;
        next unless $tree eq $root || (realpath($tree)//'') eq $root;
        $r{$role} = 1;
    }
    return keys(%r) == 1?(keys %r)[0]:undef;
}

sub resolve_service_inventory {
    my ($catalogue, $standard) = @_;
    my %u = %$standard;
    my @block;
    my %seen;
    for my $v (@$catalogue) {
        my $name = $v->{Id};
        next if $seen{$name}++;
        next if grep {($_->{name}//'') eq $name && ($_->{LoadState}//'') eq 'loaded'} values %u;
        my $r = selected_service_role($v);
        if (!defined $r) {
            # WorkingDirectory alone cannot identify the role of a wrapper.
            if (service_references_tree($v)) {
                my $actual = unit_info('spider', $name);
                push @block, "Unrecognized active associated unit: $name"
                    unless $actual->{ok} && unit_stopped($actual);
            }
            next;
        }
        my $actual = unit_info($r, $name);
        if (!$actual->{ok} || !$actual->{associated} || ($actual->{LoadState}//'') ne 'loaded'
            || (selected_service_role($actual)//'') ne $r) {
            push @block, "Unverified custom unit: $name (association or status unavailable)";
            next;
        }
        # Keep the observed account visible even when the operational policy
        # blocks this otherwise unambiguously associated custom unit.
        my $problem = unit_definition_error($actual, $r);
        push @block, "Unverified custom unit: $name ($problem)"
            if length($problem) && !unit_stopped($actual);
        if (($u{$r}{LoadState}//'') ne 'not-found') {
            push @block, "Multiple or conflicting units for $r: $u{$r}{name}, $name";
            next;
        }
        $u{$r} = $actual;
    }
    return (\%u, \@block);
}

sub service_inventory {
    my %standard = map {$_ => unit_info($_)} @stop;
    return (\%standard, []) if $systemd_fixture;
    my ($ok, $records) = service_catalogue();
    if (!$ok) {
        print "WARNING: optional custom-unit catalogue unavailable; checking standard units and actual processes.\n";
        return (\%standard, []);
    }
    # Preserve the previously validated contract for the three standard
    # unit names. Custom units additionally require the direct entry point.
    return resolve_service_inventory($records, \%standard);
}

sub transaction_unit_name {
    my ($r) = @_;
    my $name = ($j && $j->{services} && $j->{services}{$r})?$j->{services}{$r}{unit_name}:undef;
    $name = $units{$r} unless defined $name;
    fail('invalid journal unit name') unless $name =~  /\A[A-Za-z0-9_][A-Za-z0-9_.@-]*\.service\z/;
    return $name;
}

sub known_unit_processes {
    my ($u) = @_;
    my %known;
    for my $pid (all_pids()) {
        my $p = proc_info($pid) or next;
        for my $v (values %$u) {
            next unless $v->{confirmed};
            my $cg = $v->{ControlGroup};
            if ($p->{cgroup} =~ /(?:^|\n)[^\n]*?:\Q$cg\E(?:\/|\n|$)/) {
                $known{$pid} = $p->{start};
                last
            }
        }
    }
    return \%known;
}

# Definition identity is separate from the unit's own stop policy.
sub unit_definition_error {
    my ($v, $role) = @_;
    return 'systemd status unavailable' unless $v->{ok};
    return 'unit is not loaded' unless ($v->{LoadState}//'') eq 'loaded';
    return 'unit is not associated with the selected installation' unless $v->{associated};
    return 'unit definition could not be read' unless $v->{unit_sha};
    return 'unit has pending systemd reload; reconcile its definition before restarting'
        if ($v->{NeedDaemonReload}//'') ne 'no';
    return '';
}

sub unit_definition_ok {
    return unit_definition_error(@_) eq '';
}

# Before stop, confirm the main process identity. After stop, verify the whole cgroup.
sub unit_stop_error {
    my ($v, $role) = @_;
    my $problem = unit_definition_error($v, $role);
    return $problem if length $problem;
    return 'active service process not verified'
        if ($v->{ActiveState}//'') eq 'active' && !$v->{confirmed};
    if (($v->{ActiveState}//'') eq 'active' && ($v->{KillMode}//'') eq 'process') {
        my $members = unit_members($v);
        return 'process-only stop: MainPID missing or changed in cgroup'
            unless $v->{MainPID} && same($members->{$v->{MainPID}}, $v->{pid_start});
    }
    # systemctl owns the stop policy. adapter_stop checks PID and cgroup
    # after the stop. Never rename a tree if a process remains.
    return '';
}

sub unit_members {
    my ($v) = @_;
    my %p;
    my $cg = $v->{ControlGroup}//'';
    my $name = $v->{name}//'';
    fail('invalid service name for cgroup inspection')
        unless $name =~  /\A[A-Za-z0-9_.@-]+\.service\z/;
    my $exact=$cg =~ m{^/(?:[^/]+/)*\Q$name\E$};
    # systemctl may omit ControlGroup once stopped. Look for the exact unit
    # component in every visible cgroup rather than treating an empty value as proof.
    for my $pid (all_pids()) {
        my $q = proc_info($pid) or next;
        my $matches = $exact ? ($q->{cgroup} =~ /(?:^|\n)[^\n]*?:\Q$cg\E(?:\n|\/|$)/) : ($q->{cgroup} =~ /(?:^|\n)[^\n]*?:\/(?:[^\/\n]+\/)*\Q$name\E(?:\n|\/|$)/);
        $p{$pid} = $q->{start} if $matches;
    }
    return \%p;
}

sub unit_stopped {
    my ($v) = @_;
    return (($v->{ActiveState}//'') =~  /\A(?:inactive|failed)\z/ && !($v->{MainPID}//0)
        && !keys %{unit_members($v)})?1:0;
}

# An installed but stopped/failed unit must not take precedence over a
# manual instance. Its definition and empty cgroup are still mandatory.
sub manual_companion_safe {
    my ($v) = @_;
    return 0 unless $v->{ok};
    my $load = $v->{LoadState}//'';
    return 0 unless $load eq 'not-found' || ($load eq 'loaded' && $v->{associated} && $v->{unit_sha});
    return unit_stopped($v);
}

sub unit_identity {
    my ($v) = @_;
    return join(':',
        map {$v->{$_}//''} qw(MainPID pid_start InvocationID ActiveEnterTimestampMonotonic));
}

sub host_inventory {
    my %u = map {$_ => unit_info($_)} @stop;
    my $blocked = 0;
    for my $r (@stop) {
        my $v = $u{$r};
        printf "UNIT %s load=%s active=%s pid=%s associated=%d identity=%s\n", $v->{name},
            $v->{LoadState}//'unknown', $v->{ActiveState}//'unknown', $v->{MainPID}//0,
            $v->{associated}, $v->{confirmed}?'CONFIRMED':'NOT_CONFIRMED';
        $blocked = 1 unless ($v->{LoadState}//'') eq 'not-found' || (unit_definition_ok($v, $r)
            && ((($v->{ActiveState}//'') eq 'inactive' && unit_stopped($v))
            || (($v->{ActiveState}//'') eq 'active' && $v->{confirmed})));
        if (($v->{LoadState}//'') eq 'loaded') {
            my $problem = unit_stop_error($v, $r);
            if (length $problem) {
                print "SERVICE BLOCK $r: $problem\n";
                $blocked = 1;
            }
        }
    }
    my $known = known_unit_processes(\%u);
    for my $q (unknown_writers($known, $root)) {
        my $p = proc_info($q->[0]) or next;
        my $kind = manual_cluster($p);
        printf "%s pid=%s start=%s uid=%s gid=%s reason=%s argc=%d cwd=%s (argv omitted)\n",
            $kind?'MANUAL DXSPIDER':manual_candidate($p)?'MANUAL DXSPIDER CANDIDATE':'UNMANAGED',
            @$p{qw(pid start uid gid)}, $q->[1], scalar(@{$p->{argv}}), under($p->{cwd},
            $root)?json_log_string($p->{cwd}):'(outside installation)';
        $blocked = 1
    }
    print "MANUAL/UNKNOWN RESTART: requires verified plan; production disabled\n" if $blocked;
    return($blocked, \%u);
}

# Read only Linux socket ownership. /proc/net/tcp uses host-endian words.

# ==========================================================================
# 06. TCP listeners, manual identity and service probes
# ==========================================================================

sub tcp_listeners {
    my @out;
    for my $family (4, 6) {
        my $path = $family == 4?'/proc/net/tcp':'/proc/net/tcp6';
        next if $family == 6 && !-e $path;
        for my $line (split /\n/, read_file($path)) {
            $line =~ s/^\s+//;
            my @f = split /\s+/, $line;
            next unless @f >= 10 && $f[3] eq '0A' && $f[1] =~ /\A([0-9A-Fa-f]+):([0-9A-Fa-f]{4})\z/
                && $f[9] =~ /\A[1-9]\d*\z/;
            my ($raw, $port) = split /:/, $f[1];
            next unless length($raw) == ($family == 4?8:32);
            my $packed = pack('L*', map {hex($_)} $raw =~ /(.{8})/g);
            my $addr = inet_ntop($family == 4?AF_INET:AF_INET6, $packed);
            push @out, {family => $family, address => $addr, port => hex($port), inode => $f[9]}
                if defined $addr;
        }
    }
    return @out;
}

sub listener_owners {
    my ($known) = @_;
    my %owned;
    my $net = readlink('/proc/self/ns/net')//'';
    fail('cannot identify network namespace') unless length $net;
    for my $pid (keys %$known) {
        my $p = proc_info($pid) or next;
        next unless $p->{start} eq $known->{$pid};
        next unless (readlink("/proc/$pid/ns/net")//'') eq $net;
        opendir my $d, "/proc/$pid/fd" or next;
        my @fd = grep {/^[0-9]+$/} readdir $d;
        closedir $d;
        my %s;
        for my $fd (@fd) {
            my $v = readlink("/proc/$pid/fd/$fd")//'';
            $s{$1} = 1 if $v =~ /\Asocket:\[([0-9]+)\]\z/
        }
        my $now = proc_info($pid);
        next unless $now && $now->{start} eq $p->{start};
        push @{$owned{$_}}, 0+$pid for keys %s;
    }
    return \%owned;
}

sub loopback_candidate {
    my ($l, $port) = @_;
    return $l->{port} == $port && ($l->{address} eq '127.0.0.1' || $l->{address} eq '0.0.0.0'
        || $l->{address} eq '::' || $l->{address} eq '::ffff:127.0.0.1'
        || $l->{address} eq '::ffff:0.0.0.0');
}

# For a systemd service, classify descriptor holders against the confirmed
# cgroup, not against a PID list taken before children fork. Every observed
# holder must still have the same PID/start identity and belong to that unit.
# A disappearing holder is an unstable observation, not proof of foreign
# ownership. The readiness loop may retry only that transient condition.
sub require_unit_listener {
    my ($r, $port, $v) = @_;
    my $cg = $v->{ControlGroup}//'';
    my $name = $v->{name}//'';
    fail("unconfirmed listener unit $r") unless $v->{confirmed}
        && $name =~ /\A[A-Za-z0-9_.@-]+\.service\z/
        && $cg =~ m{\A/(?:[^/]+/)*\Q$name\E\z};
    my @l = grep {loopback_candidate($_, $port)} tcp_listeners();
    fail("no loopback listener for $r port $port") unless @l;
    my %observed;
    for my $pid (all_pids()) {
        my $p = proc_info($pid) or next;
        $observed{$pid} = $p->{start};
    }
    my $owners = listener_owners(\%observed);
    my $net = readlink('/proc/self/ns/net')//'';
    fail('cannot identify network namespace') unless length $net;
    for my $l (@l) {
        my $inode = $l->{inode};
        my $holders = $owners->{$inode} // [];
        fail("listener not owned by expected process set: $r port $port") unless @$holders;
        for my $pid (@$holders) {
            my $p = proc_info($pid);
            fail("listener ownership snapshot changed: $r port $port") unless $p
                && same($p->{start}, $observed{$pid});
            fail("listener ownership snapshot changed: $r port $port")
                unless (readlink("/proc/$pid/ns/net")//'') eq $net;
            if ($p->{cgroup} !~ /(?:^|\n)[^\n]*?:\Q$cg\E(?:\n|\/|$)/) {
                print STDERR "LISTENER FOREIGN role=$r port=$port inode=$inode pid=$pid start=$p->{start}\n";
                fail("listener also held by another process: $r port $port");
            }
        }
    }
    my $socket = join(',', sort map {$_->{inode}} @l);
    my $after = join(',', sort map {$_->{inode}} grep {loopback_candidate($_, $port)} tcp_listeners());
    fail("listener ownership snapshot changed: $r port $port") unless $after eq $socket;
    return $socket;
}

sub require_listener {
    my ($r, $port, $known, $unit) = @_;
    return require_unit_listener($r, $port, $unit) if $unit;
    my @l = grep {loopback_candidate($_, $port)} tcp_listeners();
    my $owned = listener_owners($known);
    fail("no loopback listener for $r port $port") unless @l;
    fail("listener not owned by expected process set: $r port $port")
        if grep {!$owned->{$_->{inode}}} @l;
    # Detect observed shared descriptors, e.g. sockets passed to another unit.
    # The inspection is a snapshot, not a guarantee against future descriptor passing.
    my %others;
    for my $pid (all_pids()) {
        next if exists $known->{$pid};
        my $p = proc_info($pid) or next;
        $others{$pid} = $p->{start}
    }
    my $foreign = listener_owners(\%others);
    fail("listener also held by another process: $r port $port")
        if grep {$foreign->{$_->{inode}}} @l;
    return join(',', sort map {$_->{inode}} @l);
}

# Only positively identified separate PID, mount and network namespaces
# qualify. Unknown or partially shared namespaces remain subject to the guard.
sub process_namespace_ids {
    my ($pid) = @_;
    my @ids = map {readlink("/proc/$pid/ns/$_") // ''} qw(pid mnt net);
    return \@ids;
}

sub namespaces_fully_separate {
    my ($self, $other) = @_;
    return 0 unless @$self == 3 && @$other == 3;
    my @types = qw(pid mnt net);
    for my $i (0..2) {
        my $kind = $types[$i];
        return 0 unless $self->[$i] =~ /\A$kind:\[\d+\]\z/
            && $other->[$i] =~ /\A$kind:\[\d+\]\z/
            && $self->[$i] ne $other->[$i];
    }
    return 1;
}

sub isolated_foreign_process {
    my ($p) = @_;
    my $pid = $p->{pid};
    my $self = process_namespace_ids('self');
    my $other = process_namespace_ids($pid);
    return 0 unless namespaces_fully_separate($self, $other);
    my $now = proc_info($pid);
    return 0 unless $now && $now->{start} eq $p->{start};
    my $again = process_namespace_ids($pid);
    return 0 unless @$again == 3;
    for my $i (0..2) { return 0 unless $other->[$i] eq $again->[$i]; }
    return 1;
}

sub manual_candidate {
    my ($p) = @_;
    my @a = @{$p->{argv}};
    my $exe = readlink("/proc/$p->{pid}/exe")//'';
    return 0 unless @a >= 2 && basename($exe) =~ /\Aperl(?:[0-9.]+)?\z/
        && basename($a[0]) =~ /\Aperl(?:[0-9.]+)?\z/;
    return ($a[-1]=~m{\A(?:[A-Za-z0-9_.-]+/|/)*cluster\.pl\z} && !grep {$_ ne '-w' && $_ ne '-T' && $_ ne '-t'} @a[1..$#a-1])?1:0;
}

sub manual_cluster {
    my ($p) = @_;
    return 0 unless manual_candidate($p);
    # A program may have changed cwd after exec. Failure to resolve a relative
    # argv against the current cwd does NOT prove another installation.
    my $a = $p->{argv}[-1];
    my $resolved=realpath($a=~m{^/}?$a:"$p->{cwd}/$a");
    return defined($resolved) && $resolved eq "$root/perl/cluster.pl" ? 1:0;
}

# cluster.pl changes cwd to $root after initialization. Relative argv then
# cannot be resolved against the current cwd as proof of the original exec.
# Recognize only the exact supported launch shape in this installation;
# this is discovery evidence, NOT an authorization to signal or restart.
sub manual_tree_candidate {
    my ($p, $tree) = @_;
    return 0 unless manual_candidate($p);
    my $arg = $p->{argv}[-1];
    return 0 unless @{$p->{argv}} == 2;
    return 0 unless $p->{cwd} eq $tree || $p->{cwd} eq "$tree/perl";
    return 0 unless $arg eq './cluster.pl' || $arg eq 'cluster.pl'
        || $arg eq "$tree/perl/cluster.pl";
    return 0 unless -f "$tree/perl/cluster.pl" && !-l "$tree/perl"
        && !-l "$tree/perl/cluster.pl";
    return (realpath("$tree/perl/cluster.pl")//'') eq "$tree/perl/cluster.pl";
}

# Check the actual process, not a textual restriction on ExecStart. Trailing
# arguments belong to the SYSOP's existing service, which systemd restarts.
sub observed_process_role {
    my ($p, $tree, $role) = @_;
    my @a = @{$p->{argv}//[]};
    return 0 unless @a;
    my $exe = readlink("/proc/$p->{pid}/exe")//'';
    return 0 unless basename($exe) =~ /\Aperl(?:[0-9.]+)?\z/;
    if (basename($a[0]) =~ /\Aperl(?:[0-9.]+)?\z/) {
        shift @a;
        shift @a while @a && $a[0] =~ /\A-(?:w|W|T|t)\z/;
    }
    return 0 unless @a;
    my $arg = $a[0];
    my $actual = realpath($arg =~ m{^/} ? $arg : "$p->{cwd}/$arg")//'';
    return 1 if $role eq 'spider' && $actual eq "$tree/perl/cluster.pl";
    return 1 if $role eq 'spider' && manual_tree_candidate($p,$tree);
    return 1 if $role eq 'web' && ($actual eq "$tree/dxweb/start.pl" || $actual eq "$tree/dxweb/app.pl");
    return 1 if $role eq 'admin' && $actual eq "$tree/dxweb-admin/admin.pl";
    return 0;
}

sub unmanaged_web_role {
    my ($p, $tree) = @_;
    my @a = @{$p->{argv} // []};
    return undef unless @a >= 2 && basename($a[0]) =~ /\Aperl(?:[0-9.]+)?\z/;
    my $exe = readlink("/proc/$p->{pid}/exe") // '';
    return undef unless basename($exe) =~ /\Aperl(?:[0-9.]+)?\z/;
    shift @a;
    shift @a if @a && $a[0] eq '-w';
    return undef unless @a;
    my $path = realpath($a[0] =~ m{^/} ? $a[0] : "$p->{cwd}/$a[0]");
    return undef unless defined $path && -f $path;
    return 'web' if $path eq "$tree/dxweb/app.pl" || $path eq "$tree/dxweb/start.pl";
    return 'admin' if $path eq "$tree/dxweb-admin/admin.pl";
    return undef;
}

sub manual_launch_match {
    my ($p) = @_;
    return 0 unless length($manual_launch_dir) && manual_tree_candidate($p, $root);
    return 0 unless $manual_launch_dir eq "$root/perl"
        && (realpath($manual_launch_dir)//'') eq $manual_launch_dir;
    return 0 unless $p->{cwd} eq $root || $p->{cwd} eq $manual_launch_dir;
    return 0 unless $p->{uid} == $owner && $p->{gid} == $group && $p->{ruid} == $p->{uid}
        && $p->{rgid} == $p->{gid};
    my $a = $p->{argv}[-1];
    return 0 unless $a eq './cluster.pl' || $a eq 'cluster.pl' || $a eq "$root/perl/cluster.pl";
    return (realpath($a=~m{^/}?$a:"$manual_launch_dir/$a")//'') eq "$root/perl/cluster.pl";
}

sub manual_probe_identity {
    my ($p) = @_;
    return join("\0", @$p{qw(pid start uid gid ruid rgid cwd)}, @{$p->{argv}},
        readlink("/proc/$p->{pid}/exe")//'');
}

# Discovery only: never echo cookies, headers, full body or environment. The
# observed literal is a proposal for review, not an approved health contract.

# A login prompt starts a line, possibly after a multi-line welcome banner.
# Require the complete literal; never accept an arbitrary banner as a prompt.
sub spider_prompt_matches {
    my ($reply, $expect) = @_;
    return $reply =~ /(?:\A|\r\n|\n|\r)\Q$expect\E/ ? 1 : 0;
}
sub observe_response {

    my ($type, $port) = @_;
    my $reply = '';
    my $ok = eval{
        local $SIG{ALRM} = sub{
            die "response timeout\n"
        };
        alarm 5;
        my $sock = IO::Socket::INET->new(PeerAddr => '127.0.0.1', PeerPort => $port, Proto => 'tcp',
            Timeout => 3) or die "connect failed\n";
        if ($type eq 'http') {
            print {$sock} "GET / HTTP/1.0\r\nHost: localhost\r\nConnection: close\r\n\r\n" or die "write failed\n";
        }
        while (length($reply)<65536) {
            my $n = sysread($sock, my $b, 4096);
            die "read failed\n" unless defined $n;
            last unless $n;
            $reply .= $b;
            last if $type eq 'banner' && spider_prompt_matches($reply, 'login: ');
            last if $type eq 'http' && $reply=~m{</title>}i;
        }
        close $sock;
        1;
    };
    alarm 0;
    fail('no usable response') unless $ok || length $reply;
    if ($type eq 'banner' && spider_prompt_matches($reply, 'login: ')) {
        return {type => 'prompt', port => $port, expect => 'login: '}
    }
    if ($type eq 'banner') {
        my ($line) = $reply =~ /([^\r\n]{1,250})\r?\n/;
        fail('no complete banner line') unless defined($line) && $line !~ /[^\x20-\x7e]/;
        return {type => $type, port => $port, expect => $line};
    }
    my($status)=$reply=~m{\AHTTP/1\.[01] (\d{3})[^\r\n]*\r\n};fail('no valid HTTP status') unless defined $status;
    my $i = index($reply, "\r\n\r\n");
    fail('incomplete HTTP headers') if $i < 0;
    my $body = substr($reply, $i + 4);
    my ($title) = $body =~ m{<title[^>]*>([^<\r\n]{1,200})</title>}i;
    if (defined $title) {
        require Encode;
        my $decoded = eval {
            Encode::decode('UTF-8', $title, Encode::FB_CROAK())
        };
        $title = $decoded if defined $decoded;
    }
    return {type => $type, port => $port, path => '/', status => 0+$status, (defined($title)
        && $title =~ /\A[^\x00-\x1f\x7f]+\z/?(expect => $title):())};
}

sub observe_owned_endpoint {
    my ($r, $type, $port, $known, $check, $unit) = @_;
    my $socket = require_listener($r, $port, $known, $unit);
    my $obs = observe_response($type, $port);
    $check->();
    fail('listener changed during observation') unless require_listener($r, $port,
        $known, $unit) eq $socket;
    return $obs;
}

sub describe_process {
    my ($p) = @_;
    my $comm = optional_read("/proc/$p->{pid}/comm");
    chomp $comm;
    my $status = optional_read("/proc/$p->{pid}/status");
    my ($ppid) = $status =~ /^PPid:\s*(\d+)/m;
    my $parent = defined($ppid)?optional_read("/proc/$ppid/comm"):'';
    chomp $parent;
    print 'PROCESS ', $json->encode({pid => $p->{pid}, start => $p->{start}, uid => $p->{uid},
        gid => $p->{gid}, comm => $comm, ppid => $ppid, parent_comm => $parent,
        session => $p->{session}, tty_nr => $p->{tty_nr}, ruid => $p->{ruid}, rgid => $p->{rgid},
        cwd => under($p->{cwd}, $root)?$p->{cwd}:'outside', argc => scalar @{$p->{argv}},
        manual_cluster => manual_cluster($p)?1:0, manual_candidate => manual_candidate($p)?1:0}),
        "\n";
    # Print exact argv only for a narrow, secret-free Perl invocation of cluster.pl.
    my @a = @{$p->{argv}};
    if (manual_candidate($p)) {
        print 'MANUAL ARGV ', $json->encode(\@a),
            " (observation only; no production authorization)\n";
        my $exe = readlink("/proc/$p->{pid}/exe")//'';
        my %io;
        for my $fd (0..2) {
            my $target = readlink("/proc/$p->{pid}/fd/$fd")//'';
            $io{$fd}=$target=~m{^/dev/(?:pts/\d+|tty\w*|null)$}?$target:$target=~/^pipe:/?'pipe':$target=~/^socket:/?'socket':length($target)?'file/other':'unavailable';
        }
        print 'MANUAL CONTEXT ', $json->encode({exe => $exe, stdio => \%io}),
            " (environment not inspected)\n";
    }
}

sub integration_check {
    fail('root required for complete process inspection') if $> != 0;
    print 'DXSpider Updater ', VERSION,
        " INTEGRATION CHECK (no stop/start or tree mutation)\nINSTALLATION $root\nBRANCH $branch\n";
    my ($blocked, $u) = host_inventory();
    my %role_known;
    my @manual;
    my $known = known_unit_processes($u);
    for my $r (@stop) {
        my $v = $u->{$r};
        print 'UNIT DETAIL ', $json->encode({role => $r,
            map {$_ => $v->{$_}} qw(
                name LoadState ActiveState SubState MainPID ControlGroup FragmentPath
                WorkingDirectory User Group NeedDaemonReload KillMode Type Result InvocationID
                unit_sha
            )}), "\n";
        $role_known{$r} = unit_members($v) if $v->{confirmed};
    }
    for my $q (unknown_writers($known, $root)) {
        my $p = proc_info($q->[0]) or next;
        describe_process($p);
        if (manual_candidate($p)) {
            my $r = manual_cluster($p)?'manual':'manual_candidate';
            $role_known{$r}{$p->{pid}} = $p->{start};
            push @manual, $p if manual_launch_match($p)
        }
    }
    my @l = tcp_listeners();
    for my $r (sort keys %role_known) {
        my $owned = listener_owners($role_known{$r});
        for my $l (@l) {
            next unless $owned->{$l->{inode}};
            print 'LISTENER ', $json->encode({role => $r, %$l, pids => $owned->{$l->{inode}}}), "\n"
        }
    }
    if (length $manual_launch_dir) {
        path_check($manual_launch_dir);
        fail('manual launch directory must be canonical installation/perl')
            unless $manual_launch_dir eq "$root/perl"
            && (realpath($manual_launch_dir)//'') eq $manual_launch_dir;
        print 'MANUAL LAUNCH MATCHES ', scalar(@manual),
            " (operator-provided launch directory; no signal/restart permission)\n";
    }
    my %ports = (spider => $spider_port, web => $web_port, admin => $admin_port);
    for my $r (@start) {
        next unless $ports{$r};
        my $ok = eval{
            my ($known, $check, $listener_unit);
            my $v = $u->{$r};
            if ($v->{confirmed} && unit_definition_ok($v, $r)) {
                $known = unit_members($v);
                $listener_unit = $v;
                $check = sub{
                    my $a = unit_info($r);
                    fail('unit changed during observation') unless $a->{confirmed}
                        && unit_definition_ok($a, $r) && same($a->{unit_sha}, $v->{unit_sha})
                        && unit_identity($a) eq unit_identity($v)
                };
            }
            elsif ($r eq 'spider' && @manual == 1
                && manual_companion_safe($v)) {
                my $p = $manual[0];
                my $id = manual_probe_identity($p);
                $known = {$p->{pid} => $p->{start}};
                $check = sub{
                    my $a = proc_info($p->{pid});
                    fail('manual process changed during observation') unless $a
                        && manual_launch_match($a) && manual_probe_identity($a) eq $id
                };
            }
            else {
                fail('no unique verified endpoint owner')
            }
            my $obs = observe_owned_endpoint($r, $r eq 'spider'?'banner':'http', $ports{$r}, $known,
                 $check, $listener_unit);
            print 'PROBE OBSERVATION ', $json->encode({role => $r, %$obs}), " (review required)\n";
            1;
        };
        print "PROBE OBSERVATION $r BLOCK: $@" unless $ok;
    }
    my $d = installed_git_changes($root);
    if ($d eq 'NO_GIT') {
        print "LOCAL CHANGES NO_GIT\n"
    } else {
        print 'LOCAL CHANGES ', $json->encode([split /\0/, $d]), "\n";
        print 'LOCAL HEAD ', git_value($root, 'rev-parse', 'HEAD'), "\n";
    }
    if (length($probe_config) || $spider_port || $web_port || $admin_port) {
        my $probes = read_probes();
        for my $r (@start) {
            next unless exists $probes->{$r};
            my $v = $u->{$r};
            my $ok = eval{
                if ($v->{confirmed}) {
                    probe_unit($r, $probes->{$r}, $v)
                } elsif ($r eq 'spider' && @manual == 1 && manual_companion_safe($v)) {
                    manual_contract($manual[0], $probes->{$r})
                } else {
                    fail('no confirmed running service')
                }1
            };
            print $ok?"PROBE $r PASS (listener owner and response verified)\n":"PROBE $r BLOCK: $@";
        }
    }
    if ($check_remote) {
        print "CHECK REMOTE primary $remote[0] branch=$branch\n";
        my $a = remote_head($remote[0], $branch);
        print "CHECK REMOTE mirror $remote[1] branch=$branch\n";
        my $b = remote_head($remote[1], $branch);
        print "REMOTE primary ", ($a//'UNAVAILABLE'), "\nREMOTE mirror ", ($b//'UNAVAILABLE'), "\n";
        print 'REMOTE RESULT ', defined($a)
            && defined($b)?($a eq $b?'MATCH':'MISMATCH'):defined($a)?'PRIMARY_ONLY':defined($b)?'MIRROR_ONLY_UNCONFIRMED_FRESHNESS':'UNAVAILABLE', "\n";
        print 'REVISION RESULT ', revision_status($root, $a, $b), "\n";
    }
    print "RESULT BLOCK; production activation disabled; verify preflight results\n";
    return 2;
}

sub read_probes {
    if ($systemd_fixture) {
        my $p = $systemd_fixture->{ports};
        return {spider => {type => 'prompt', port => $p->{spider}, expect => 'login: '},
            web => {type => 'title', port => $p->{web}, path => '/', status => 200,
                expect => 'DXSpider Web'}, admin => {type => 'title', port => $p->{admin}, path => '/',
                status => 200, expect => 'DXSpider Web Supervision'}};
    }
    return {($spider_port?(spider => {type => 'prompt', port => $spider_port,
            expect => 'login: '}):()),
        ($web_port?(web => {type => 'title', port => $web_port, path => '/', status => 200,
            expect => 'DXSpider Web'}):()), ($admin_port?(admin => {type => 'title',
            port => $admin_port,
            path => '/', status => 200, expect => 'DXSpider Web Supervision'}):())}
        unless length $probe_config;
    path_check($probe_config);
    fail('probe configuration must be canonical, outside installation')
        unless (realpath($probe_config)//'') eq $probe_config && !under($probe_config, $root);
    my $dir = dirname($probe_config);
    while (1) {
        my @d = lstat($dir);
        fail('untrusted probe configuration ancestor') unless @d && S_ISDIR($d[2]) && $d[4] == 0
            && !($d[2]&0022);
        last if $dir eq '/';
        $dir = dirname($dir)
    }
    sysopen my $fh, $probe_config, O_RDONLY|O_NOFOLLOW or fail('cannot open probe configuration');
    my @s = stat($fh);
    fail('unsafe probe configuration') unless @s && S_ISREG($s[2]) && $s[4] == 0 && !($s[2]&0022)
        && $s[7] <= 32768;
    my $raw = '';
    my $n = read($fh, $raw, 32769);
    close $fh;
    fail('invalid probe configuration size') unless defined($n) && $n == $s[7] && $n <= 32768;
    my $p = $json->decode($raw);
    fail('probe config must be an object') unless ref($p) eq 'HASH';
    for my $r (keys %$p) {
        my $v = $p->{$r};
        fail('invalid probe role') unless exists $units{$r} && ref($v) eq 'HASH';
        my %allowed = map {$_ => 1} qw(type port expect path status);
        fail('unknown probe field') if grep {!$allowed{$_}} keys %$v;
        fail('invalid probe') unless ($v->{type}//'') =~  /\A(?:banner|prompt|http|title)\z/
            && ($v->{port}//'') =~  /\A\d+\z/ && $v->{port}>0 && $v->{port}<65536
            && defined($v->{expect}) && !ref($v->{expect}) && length($v->{expect})
            && length($v->{expect}) <= 4096;
        if ($v->{type} eq 'http' || $v->{type} eq 'title') {
            fail('invalid HTTP probe') unless ($v->{path}//'') =~ m{\A/[^\x00-\x20\x7f]*\z} && ($v->{status}//'') =~ /\A[1-5]\d\d\z/
        }
    }
    return $p;
}

sub probe_service {
    my ($r, $p) = @_;
    fail("missing confirmed functional probe for $r") unless ref($p) eq 'HASH';
    my $ok = eval {
        local $SIG{ALRM} = sub{
            die "probe timeout\n"
        };
        my $budget = 5;
        if (defined $readiness_deadline) {
            my $remaining = $readiness_deadline-monotonic_now();
            die "probe deadline expired\n" unless $remaining > 0;
            $budget = $remaining if $remaining < $budget;
        }
        alarm $budget;
        my $sock = IO::Socket::INET->new(PeerAddr => '127.0.0.1', PeerPort => $p->{port},
            Proto => 'tcp', Timeout => ($budget < 3 ? $budget : 3)) or die "connect failed\n";
        if ($p->{type} eq 'http' || $p->{type} eq 'title') {
            print {$sock} "GET $p->{path} HTTP/1.0\r\nHost: localhost\r\nConnection: close\r\n\r\n" or die "probe write failed\n"
        }
        my $reply = '';
        my $matched = 0;
        while (length($reply)<65536) {
            my $n = sysread($sock, my $b, 4096);
            die "probe read failed\n" unless defined $n;
            last unless $n;
            $reply .= $b;
            if ($p->{type} eq 'prompt') {
                $matched = $r eq 'spider' ? spider_prompt_matches($reply, $p->{expect}) : index($reply, $p->{expect}) == 0;
                last if $matched
            }
            elsif ($p->{type} eq 'banner') {
                $matched = index($reply, $p->{expect}) >= 0;
                last if $matched
            }
            elsif($reply =~ m{\AHTTP/1\.[01] (\d{3})[^\r\n]*\r\n} && $1==$p->{status}) {
                my $i = index($reply, "\r\n\r\n");
                $matched = $i >= 0 && index(substr($reply, $i+4), $p->{expect}) >= 0;
                if ($p->{type} eq 'title') {
                    my($title)=$i>=0?substr($reply,$i+4)=~m{<title\b[^>]*>([^<\r\n]{1,200})</title>}i:();
                    $matched = defined($title) && index($title, $p->{expect}) == 0;
                    $matched = 0 if $r eq 'web' && $p->{expect} eq 'DXSpider Web' && defined($title)
                    && index($title, 'DXSpider Web Supervision') == 0;
                }
                last if $matched
            }
        }
        close $sock;
        alarm 0;
        die "functional response mismatch\n" unless $matched;
        1;
    };
    alarm 0;
    fail("functional probe failed for $r") unless $ok;
}

sub probe_unit {
    my ($r, $p, $v) = @_;
    fail("missing confirmed functional probe for $r") unless ref($p) eq 'HASH';
    fail("unconfirmed unit for $r") unless unit_definition_ok($v, $r) && $v->{confirmed};
    my $id = unit_identity($v);
    my $socket = require_listener($r, $p->{port}, undef, $v);
    probe_service($r, $p);
    my $after = unit_info($r, $v->{name});
    fail("unit changed during probe $r") unless unit_definition_ok($after, $r) && $after->{confirmed}
        && same($after->{unit_sha}, $v->{unit_sha}) && unit_identity($after) eq $id;
    fail("listener changed during probe $r") unless require_listener($r, $p->{port},
        undef, $after) eq $socket;
}

sub required_runtime_modules {
    return qw(
        EV Mojolicious JSON JSON::XS Data::Structure::Util Math::Round Net::CIDR::Lite DBI
        DBD::SQLite Date::Parse HTML::Parser IO::Socket::INET6 Archive::Zip Curses
        Mail::Internet Digest::SHA LWP::UserAgent LWP::Parallel::UserAgent DB_File IO::Pty
        Authen::SASL Net::SMTP::SSL Email::Sender
    );
}

sub missing_runtime_modules {
    my ($includes, @prefix) = @_;
    my @missing;
    for my $m (required_runtime_modules()) {
        my ($ok) = capture_status('timeout', '15', @prefix, $^X, @$includes, '-e',
            'my $m=shift; (my $f=$m)=~s!::!/!g; exit(eval { require "$f.pm"; $m->VERSION(7.26) if $m eq "Mojolicious"; 1 } ? 0 : 1);', $m);
        push @missing, $m unless $ok
    }
    return @missing;
}

# DXSSH uses the native libssh.so.4 ABI through FFI::Platypus, not libssh2.
# Check the actual Perl and dynamic loader, not merely installed package names.
sub dxssh_ffi_ready {
    my (@prefix) = @_;
    my ($ok) = capture_status('timeout', '15', @prefix, $^X, '-e',
        'require FFI::Platypus; FFI::Platypus->VERSION(2.00); require FFI::Platypus::Buffer; require FFI::Platypus::Memory;');
    return $ok;
}

sub dxssh_runtime_check {
    my (@prefix) = @_;
    my $probe = <<'DXSSH_CHECK';
use strict;
use warnings;
require FFI::Platypus;
FFI::Platypus->VERSION(2.00);
require FFI::Platypus::Buffer;
require FFI::Platypus::Memory;
require Mojolicious;
no warnings 'once';
my $ffi = FFI::Platypus->new(api=>2);
$ffi->lib('libssh.so.4');
my $v = $ffi->function('ssh_version', ['int'], 'string')->call(0)//'';
my ($ma,$mi,$pa) = $v =~ /\A(\d+)\.(\d+)\.(\d+)/;
die "DXSSH: requires libssh >= 0.10.6 (found $v)\n"
    unless defined($pa) && ($ma>0 || $mi>10 || ($mi==10 && $pa>=6));
die "DXSSH: libssh init failed\n" unless $ffi->function('ssh_init', [], 'int')->call()==0;
print "libssh $v; Perl $^V; Mojolicious $Mojolicious::VERSION; FFI::Platypus $FFI::Platypus::VERSION\n";
DXSSH_CHECK
    my ($ok, $details) = capture_status('timeout', '15', @prefix, $^X, '-e', $probe);
    print 'DXSSH runtime: ', ($ok ? $details : "NOT READY (libssh >= 0.10.6 and FFI::Platypus >= 2.00 required)\n");
    return $ok;
}

# Existing older branches may not contain DXSSH. The dependency policy still
# applies to clean installs and updates, but a gateway check needs that file.
# Never execute downloaded or installation-owned Perl source as root.
sub dxssh_gateway_check {
    my ($tree, @prefix) = @_;
    my $gateway = "$tree/perl/DXSSH/gateway.pl";
    return 1 unless exists_path($gateway);
    fail('unsafe DXSSH gateway') unless -f $gateway && !-l $gateway;
    fail('DXSSH gateway check must run under the installation account')
        if $> == 0 && !@prefix;
    my ($ok, $details) = capture_status('timeout', '30', @prefix, $^X, $gateway, '--check');
    print 'DXSSH gateway: ', ($ok ? $details : "NOT READY\n");
    return $ok;
}

sub runtime_modules {
    my ($need_ssh) = @_;
    my @missing = missing_runtime_modules(["-I$root/local", "-I$root/perl"], as_owner());
    print 'RUNTIME dependency inventory (Bash v0.6.22): ', (@missing?'MISSING '.join(',',
        @missing):'OK'), "\n";
    my $ssh_ok = !$need_ssh || dxssh_runtime_check(as_owner());
    return !@missing && $ssh_ok;
}

# Fixture process adapter. Workers are actual independent writers. Signals are
# sent only to exact argv + nonce + workspace matches, checked again immediately.

# ==========================================================================
# 07. Isolated fixture workers
# ==========================================================================

sub fixture_marker {
    my ($b) = @_;
    path_check($b);
    fail('fixture location forbidden') if under($b, '/spider') || under($b, '/tmp')
        || under($b, '/var/tmp');
    fail('unsafe fixture root') unless (realpath($b)//'') eq $b && -f "$b/.fixture"
        && !-l "$b/.fixture";
    my @s = stat($b);
    fail('fixture ownership/mode invalid') unless $s[4] == $> && !($s[2]&0077);
    my $t = read_file("$b/.fixture");
    fail('invalid fixture marker') unless $t =~  /\A[0-9a-f]{48}\z/;
    return $t;
}

sub fixture_pids {
    my ($r) = @_;
    my @p;
    my $t = fixture_marker($base);
    for my $pid (all_pids()) {
        my $p = proc_info($pid) or next;
        my @a = @{$p->{argv}};
        next unless @a == 10 && (realpath($a[0])//'') eq (realpath($^X)//'') && $a[1] eq $script
            && join("\0", @a[2..9]) eq join("\0", '--mode', 'worker', '--base', $base, '--role', $r,
            '--token', $t);
        push @p, $p
    }
    return @p;
}

sub fixture_db_connect {
    require DBI;
    require DBD::SQLite;
    my $h = DBI->connect('dbi:SQLite:dbname=local_data/fixture.db', '', '', {RaiseError => 1,
        PrintError => 0});
    $h->do('PRAGMA journal_mode=WAL');
    $h->do('CREATE TABLE IF NOT EXISTS events (seq INTEGER PRIMARY KEY, stamp INTEGER NOT NULL)');
    return $h;
}

sub worker {
    my $t = fixture_marker($base);
    fail('invalid worker identity') unless $token eq $t && exists $units{$role};
    my $r = "$base/live";
    fail('fixture live absent') unless -d "$r/local_data" && !-l "$r/local_data";
    chdir($r) or fail('worker cwd');
    my $db;
    my $db_enabled = $role eq 'spider' && -f "$base/sqlite.enabled";
    my $ticks = 0;
    my $stopper = sub{
        eval{
            $db->disconnect if $db
        };
        exit 0
    };
    $SIG{TERM} = $stopper;
    $SIG{INT} = $stopper;
    while (1) {
        open my $h, '>>', "local_data/$role.writer" or exit 4;
        print {$h} time." $$\n" or exit 5;
        close $h or exit 6;
        if ($role eq 'spider') {
            my $p = 'local_data/transient.writer';
            open my $w, '>', $p or exit 7;
            print {$w} "transient\n";
            close $w;
            unlink $p;
            # When DXSpider's own SQLite modules are present, generate real WAL traffic
            # and periodically close/reopen the connection, reproducing WAL/SHM churn.
            if ($db_enabled) {
                $db ||= fixture_db_connect();
                $db->do('INSERT INTO events(stamp) VALUES (?)', undef, time);
                if (++$ticks%8 == 0) {
                    $db->disconnect;
                    undef $db
                }
            }
        }
        sleep .08;
    }
}

sub worker_start {
    my ($r) = @_;
    return if fixture_pids($r);
    my $pid = fork();
    fail('fork failed') unless defined $pid;
    if (!$pid) {
        setsid();
        open STDIN, '<', '/dev/null';
        open STDOUT, '>>', "$base/workers.log";
        open STDERR, '>&', \*STDOUT;
        exec {$^X} $^X, $script, '--mode', 'worker', '--base', $base, '--role', $r, '--token',
            fixture_marker($base) or POSIX::_exit(127)
    }
    for (1..100) {
        return if fixture_pids($r);
        sleep .03
    }
    fail("worker $r start timeout")
}

sub worker_stop {
    my ($r) = @_;
    for my $p (fixture_pids($r)) {
        my $again = proc_info($p->{pid});
        fail('worker PID identity changed') unless $again && $again->{start} eq $p->{start}
            && join("\0", @{$again->{argv}}) eq join("\0", @{$p->{argv}});
        kill('TERM', $p->{pid}) or fail("worker stop $r: $!")
    }
    for (1..100) {
        waitpid(-1, WNOHANG);
        return unless fixture_pids($r);
        sleep .03
    }
    fail("worker $r stop timeout")
}

# Manual lifecycle: the journal owns identities, not arbitrary PID numbers.
# pidfd makes the signal target stable even if the numeric PID is reused.

# ==========================================================================
# 08. Manual process lifecycle and PID safety
# ==========================================================================

sub boot_id {
    my $b = read_file('/proc/sys/kernel/random/boot_id');
    chomp $b;
    fail('invalid boot identity') unless $b =~ /\A[0-9a-f-]{36}\z/;
    return $b
}

# Linux v5.4 x86 syscall tables: i386 and native x86-64.
# Select the Perl ABI, not uname (which can report a different kernel ABI).
sub pidfd_x86_fallback {
    my ($os, $arch, $ptrsize) = @_;
    return unless $os eq 'linux';
    return (434, 424) if ($ptrsize == 4 && $arch =~ /\Ai[3-6]86-linux(?:-|\z)/)
        || ($ptrsize == 8 && $arch =~ /\Ax86_64-linux(?:-|\z)/);
    return;
}
sub pidfd_numbers {
    use feature 'state';
    state $verified;
    return @$verified if $verified;
    fail('manual lifecycle requires Linux') unless $^O eq 'linux';
    my $ok = eval { require 'syscall.ph'; 1 };
    my ($op, $sig);
    if ($ok && defined(&SYS_pidfd_open) && defined(&SYS_pidfd_send_signal)) {
        ($op, $sig) = (SYS_pidfd_open(), SYS_pidfd_send_signal());
    } else {
        require Config;
        my $arch = $Config::Config{archname};
        my $ptrsize = $Config::Config{ptrsize};
        ($op, $sig) = pidfd_x86_fallback($^O, $arch, $ptrsize);
        fail("manual lifecycle requires Linux pidfd syscall definitions (Perl ABI $arch)")
            unless defined($op) && defined($sig);
        # If a partial header loaded successfully, refuse inconsistent values.
        fail('pidfd syscall definitions disagree with the verified x86 ABI')
            if $ok && ((defined(&SYS_pidfd_open) && SYS_pidfd_open() != $op)
                || (defined(&SYS_pidfd_send_signal) && SYS_pidfd_send_signal() != $sig));
    }
    fail('invalid pidfd syscall definitions') unless defined($op) && defined($sig)
        && $op =~ /\A[1-9][0-9]*\z/ && $sig =~ /\A[1-9][0-9]*\z/ && $op != $sig;
    # Probe only this process, without delivering a signal. No PID-based fallback.
    my $fd = syscall(0+$op, 0+$$, 0);
    fail("manual lifecycle pidfd_open self-test failed: $!") if $fd < 0;
    my $rc = syscall(0+$sig, 0+$fd, 0, 0, 0);
    my $err = "$!";
    my $closed = POSIX::close(0+$fd);
    fail("manual lifecycle pidfd_send_signal self-test failed: $err") if $rc != 0;
    fail("manual lifecycle pidfd self-test close failed: $!") unless defined($closed) && $closed == 0;
    $verified = [0+$op, 0+$sig];
    return @$verified;
}

sub pidfd_open {
    my ($pid) = @_;
    my ($op) = pidfd_numbers();
    my $fd = syscall(0+$op, 0+$pid, 0);
    fail("pidfd_open failed: $!") if $fd<0;
    open my $h, '<&=', $fd or fail("pidfd handle: $!");
    fcntl($h, F_SETFD, FD_CLOEXEC) or fail('pidfd close-on-exec');
    return $h;
}

sub manual_guard {
    return if LIVE_ENABLED && !$fixture && $> == 0;
    if ($fixture && defined($base) && $root eq "$base/live" && defined($work)
        && $work eq "$base/.dxs-updater-live") {
        fixture_marker($base);
        return
    }
    fail('live disabled: manual lifecycle');
}

sub proc_groups {
    my ($pid) = @_;
    my ($s) = optional_read("/proc/$pid/status") =~ /^Groups:[ \t]*([^\n]*)/m;
    fail('cannot inspect supplementary groups') unless defined $s;
    return [sort {$a<=>$b} grep {length} split /\s+/, $s]
}

sub manual_web_launch_match {
    my ($p, $role) = @_;
    return 0 unless $role eq 'web' || $role eq 'admin';
    return 0 unless observed_process_role($p, $root, $role) && $p->{uid} == $owner
        && $p->{ruid} == $p->{uid} && $p->{rgid} == $p->{gid};
    my $dir = $role eq 'web' ? 'dxweb' : 'dxweb-admin';
    return 0 unless $p->{cwd} eq $root || $p->{cwd} eq "$root/$dir";
    return 0 unless (realpath($p->{cwd})//'') eq $p->{cwd};
    my @a = @{$p->{argv}};
    return 0 unless @a == 5 && basename($a[0]) =~ /\Aperl(?:[0-9.]+)?\z/;
    my $entry = realpath($a[1] =~ m{^/} ? $a[1] : "$p->{cwd}/$a[1]")//'';
    return 0 unless $entry eq "$root/$dir/".($role eq 'web'?'app.pl':'admin.pl');
    return 0 unless $a[2] eq 'daemon' && $a[3] eq '-l'
        && $a[4] =~ m{\Ahttp://(?:127\.0\.0\.1|0\.0\.0\.0|localhost|\[::\]|\[::1\]):([1-9]\d{0,4})\z} && $1<65536;
    return 1;
}

sub manual_environment {
    my ($p) = @_;
    my $data = read_file("/proc/$p->{pid}/environ");
    fail('manual environment unavailable or oversized') unless length($data) && length($data)<1048576;
    my %env;
    for my $entry (split /\0/, $data) {
        my ($k,$v) = split /=/, $entry, 2;
        fail('manual environment cannot be reproduced') unless defined($v)
            && length($k) && !exists($env{$k});
        $env{$k} = $v;
    }
    my ($mask) = optional_read("/proc/$p->{pid}/status") =~ /^Umask:\s*([0-7]{4})\s*$/m;
    fail('manual process umask unavailable') unless defined $mask;
    return ($data, $mask, \%env);
}

# The launch environment may contain secrets. Keep it only in a protected
# root-owned transaction file, never in the journal or UI/log output.
sub save_manual_environments {
    for my $r (@start) {
        my $s = $j->{services}{$r};
        next unless ($s->{kind}//'') eq 'manual' && $s->{env_sha};
        my $p = manual_process($s) or fail("manual $r disappeared before stop");
        my ($raw,$mask) = manual_environment($p);
        fail("manual $r launch context changed") unless sha256_hex($raw) eq $s->{env_sha}
            && $mask eq $s->{umask};
        atomic_write("$work/manual-$r.env", $raw);
    }
}

sub manual_contract {
    my ($p, $probe, $r) = @_;
    $r //= 'spider';
    fail('manual launch not confirmed') unless $r eq 'spider'
        ? (manual_launch_match($p) && @{$p->{argv}} == 2)
        : manual_web_launch_match($p, $r);
    my $exe = readlink("/proc/$p->{pid}/exe")//'';
    fail('unsafe Perl executable') unless $exe eq realpath($^X) && -f $exe && -x $exe;
    my @e = stat($exe);
    fail('untrusted Perl executable') unless $e[4] == 0 && !($e[2]&0022);
    my $groups = proc_groups($p->{pid});
    my $home = (getpwuid($p->{uid}))[7];
    my $user = getpwuid($p->{uid});
    fail('manual account missing') unless defined($home) && defined($user);
    my $id = {pid => $p->{pid}, start => $p->{start}, boot => boot_id()};
    my $h = pidfd_open($p->{pid});
    my $again = proc_info($p->{pid});
    fail('manual identity changed during preflight') unless $again
        && manual_probe_identity($again) eq manual_probe_identity($p);
    close $h;
    my $s = {exists => 1, initial => 1, desired => 1, kind => 'manual', uid => $p->{uid},
        gid => $p->{gid}, groups => $groups, home => $home, user => $user, exe => $exe,
        initial_process => {%$id}, initial_argv => [@{$p->{argv}}], initial_cwd => $p->{cwd},
        process => $id, probe => $probe};
    if ($r ne 'spider') {
        my ($raw,$mask) = manual_environment($p);
        $s->{role} = $r;
        $s->{launch_dir} = $p->{cwd};
        $s->{launch_args} = [@{$p->{argv}}[1..$#{$p->{argv}}]];
        $s->{env_sha} = sha256_hex($raw);
        $s->{umask} = $mask;
    }
    manual_probe($s) if $probe;
    return $s;
}

sub manual_process {
    my ($s) = @_;
    my $id = $s->{process};
    return undef unless $id && $id->{boot} eq boot_id();
    my $p = proc_info($id->{pid});
    return undef unless $p && $p->{start} eq $id->{start};
    my $r = $s->{role}//'spider';
    my $argc = $r eq 'spider' ? 2 : 1+@{$s->{launch_args}};
    if ($s->{launch_pending} && @{$p->{argv}} != $argc) {
        for (1..30) {
            sleep .1;
            $p = proc_info($id->{pid});
            return undef unless $p && $p->{start} eq $id->{start};
            last if @{$p->{argv}} == $argc
        }
    }
    fail('journal manual PID no longer matches launch contract') unless $p->{uid} == $s->{uid}
        && $p->{gid} == $s->{gid} && $p->{ruid} == $s->{uid} && $p->{rgid} == $s->{gid}
        && $json->encode(proc_groups($p->{pid})) eq $json->encode($s->{groups})
        && (readlink("/proc/$p->{pid}/exe")//'') eq $s->{exe} && @{$p->{argv}} == $argc
        && basename($p->{argv}[0]) =~ /\Aperl(?:[0-9.]+)?\z/
        && ($r eq 'spider' ? (($p->{argv}[1] eq './cluster.pl' || $p->{argv}[1] eq 'cluster.pl'
            || $p->{argv}[1] eq "$root/perl/cluster.pl") && ($p->{cwd} eq $root || $p->{cwd} eq "$root/perl"))
            : (manual_web_launch_match($p,$r) && $p->{cwd} eq $s->{launch_dir}
                && $json->encode([@{$p->{argv}}[1..$#{$p->{argv}}]]) eq $json->encode($s->{launch_args})));
    return $p;
}

# Only readiness may span the documented Spider startup chdir. The caller
# obtains $p from manual_process(), which validates the full launch contract.
# Keep the literal cwd in manual_probe_identity() for signal/preflight checks.
sub manual_readiness_identity {
    my ($s, $p) = @_;
    if (($s->{role}//'spider') eq 'spider') {
        fail('manual readiness cwd outside launch contract')
            unless $p->{cwd} eq $root || $p->{cwd} eq "$root/perl";
        return manual_probe_identity({%$p, cwd => $root});
    }
    return manual_probe_identity($p);
}

sub manual_probe {
    my ($s) = @_;
    my $p = manual_process($s) or fail('manual process not running');
    my $probe = $s->{probe} or fail('manual probe required');
    my $known = {$p->{pid} => $p->{start}};
    my $r = $s->{role}//'spider';
    my $socket = require_listener($r, $probe->{port}, $known);
    probe_service($r, $probe);
    my $after = manual_process($s);
    fail('manual process changed during probe') unless $after
        && manual_readiness_identity($s, $after) eq manual_readiness_identity($s, $p) && require_listener($r,
        $probe->{port}, $known) eq $socket;
}

sub manual_unit_safe {
    my ($s) = @_;
    return if $fixture;
    my $r = $s->{role}//'spider';
    my $v = unit_info($r, $s->{unit_name});
    fail("$r systemd state changed during manual transaction")
        unless manual_companion_safe($v)
        && ($v->{LoadState}//'') eq $s->{unit_load}
        && ($s->{unit_load} eq 'not-found' || same($v->{unit_sha}, $s->{unit_sha}));
}

sub manual_stop {
    my ($s) = @_;
    manual_guard();
    manual_unit_safe($s);
    my $p = manual_process($s);
    return unless $p;
    my $h = pidfd_open($p->{pid});
    my $sel = IO::Select->new($h);
    # A process can exit between opening the pidfd and revalidating /proc.
    if ($sel->can_read(0)) {
        waitpid($p->{pid}, WNOHANG);
        close $h;
        return
    }
    my $a = eval{
        manual_process($s)
    };
    my $err = $@;
    unless ($a && manual_probe_identity($p) eq manual_probe_identity($a)) {
        if ($sel->can_read(.25)) {
            waitpid($p->{pid}, WNOHANG);
            close $h;
            return
        }
        close $h;
        fail('manual identity changed before signal'.($err?' (contract rejected)':''));
    }
    my (undef, $sig) = pidfd_numbers();
    my $rc = syscall(0+$sig, 0+fileno($h), 15, 0, 0);
    if ($rc<0) {
        my $err = "$!";
        if ($sel->can_read(.25)) {
            waitpid($p->{pid}, WNOHANG);
            close $h;
            return
        }
        close $h;
        fail("manual TERM failed: $err")
    }

    # The kernel handle identifies the exact process already authorized for TERM.
    # During exit cwd, exe, argv and credentials may disappear or change BEFORE
    # the task reaches zombie state. Do not revalidate its launch contract then,
    # or mistake a failed /proc observation for successful termination.
    # A readable pidfd proves exit, also for non-child processes. No SIGKILL.

    my $deadline = Time::HiRes::time()+30;
    while (Time::HiRes::time()<$deadline){if($sel->can_read(.1)) {
            waitpid($p->{pid}, WNOHANG);
            close $h;
            return
        }
    }
    close $h;
    fail('manual service did not stop after TERM');
}

sub manual_start {
    my ($s) = @_;
    manual_guard();
    manual_unit_safe($s);
    return if manual_process($s);
    my $r = $s->{role}//'spider';
    my $cwd = $r eq 'spider'?"$root/perl":$s->{launch_dir};
    my @args = $r eq 'spider'?('./cluster.pl'):@{$s->{launch_args}};
    my $entry = $args[0] =~ m{^/}?$args[0]:"$cwd/$args[0]";
    my $expected = $r eq 'spider'?"$root/perl/cluster.pl":$r eq 'web'?"$root/dxweb/app.pl":"$root/dxweb-admin/admin.pl";
    fail('manual start requires actual active tree') unless -f $entry && (realpath($entry)//'') eq $expected
        && (realpath($cwd)//'') eq $cwd;
    my %env;
    if ($r ne 'spider') {
        my $path = "$work/manual-$r.env";
        my @st = lstat($path);
        fail('unsafe manual environment') unless @st && S_ISREG($st[2]) && $st[3]==1
            && $st[4]==$> && !($st[2]&0077);
        my $raw = read_file($path);
        fail('manual environment changed') unless sha256_hex($raw) eq $s->{env_sha};
        %env = map {split /=/,$_,2} split /\0/,$raw;
    }
    my %k;
    if (!$fixture) {
        my %u = map {$_ => unit_info($_,transaction_unit_name($_))} @start;
        %k = %{known_unit_processes(\%u)};
    } else {
        for my $other (@start) {
            $k{$_->{pid}} = $_->{start} for fixture_pids($other);
        }
    }
    for my $other (@start) {
        next if $other eq $r;
        my $v = $j->{services}{$other};
        next unless ($v->{kind}//'') eq 'manual';
        my $p = manual_process($v);
        $k{$p->{pid}} = $p->{start} if $p;
    }
    require_no_unknown_writers(\%k, $root);

    # Parent records PID/start/boot before releasing a child to execute. If the
    # updater dies before the release, EOF makes the child exit without exec.

    my $log = "$work/manual-$r.log";
    sysopen my $out, $log, O_WRONLY|O_APPEND|O_CREAT|O_NOFOLLOW, 0600 or fail("manual log: $!");
    my @ls = stat($out);
    fail('unsafe manual log') unless @ls && S_ISREG($ls[2]) && $ls[3] == 1 && $ls[4] == $>
        && !($ls[2]&0077);
    $out->sync or fail('sync manual log');
    sync_dir($work);
    pipe(my $rd, my $wr) or fail('manual launch pipe');
    my $pid = fork();
    fail('manual fork failed') unless defined $pid;
    if (!$pid) {
        close $lock if defined $lock;
        close $wr;
        my $n = sysread($rd, my $go, 1);
        POSIX::_exit(125) unless defined($n) && $n == 1 && $go eq 'G';
        close $rd;
        eval {
            defined(setsid()) && getpgrp() == $$ or die 'setsid';
            open STDIN, '<', '/dev/null' or die 'stdin';
            open STDOUT, '>&', $out or die 'stdout';
            open STDERR, '>&', \*STDOUT or die 'stderr';
            close $out;
            if ($> == 0) {
                $) = join(' ', $s->{gid}, @{$s->{groups}});
                $( = $s->{gid};
                POSIX::setgid($s->{gid}) == 0 or die 'setgid';
                POSIX::setuid($s->{uid}) == 0 or die 'setuid';
            }
            die 'credentials' unless $> == $s->{uid} && $< == $s->{uid} && 0+$) == $s->{gid}
                && 0+$( == $s->{gid};
            die 'supplementary groups' unless $json->encode(proc_groups($$)) eq $json->encode($s->{groups});
            chdir($cwd) or die 'chdir';
            if ($r eq 'spider') {
                %ENV = (PATH => '/usr/sbin:/usr/bin:/sbin:/bin', HOME => $s->{home}, USER => $s->{user},
                    LOGNAME => $s->{user}, LC_ALL => 'C');
            } else {
                %ENV = %env;
                umask(oct($s->{umask}));
            }
            # All other descriptors, including the updater lock, close on exec.
            exec {$s->{exe}} $s->{exe}, @args or die 'exec';
        };
        print STDERR "manual launcher failed: $@\n";
        POSIX::_exit(127);
    }
    close $rd;
    close $out;
    my $p = proc_info($pid) or fail('manual child identity unavailable');
    $s->{process} = {pid => $pid, start => $p->{start}, boot => boot_id()};
    $s->{launch_pending} = 1;
    checkpoint($j->{state});
    inject('crash-manual-before-release');
    {local $SIG{PIPE} = 'IGNORE';
        syswrite($wr, 'G') == 1 or fail('manual release failed')}close $wr;
    for (1..300) {
        my $q = proc_info($pid);
        fail('manual child exited before exec') unless $q && $q->{start} eq $s->{process}{start};
        my $a = eval{
            manual_process($s)
        };
        if ($a) {
            delete $s->{launch_pending};
            checkpoint($j->{state});
            inject('crash-manual-after-release');
            wait_for_readiness('manual service', sub {
                my $current = manual_process($s) or fail('manual process exited before readiness');
                return manual_readiness_identity($s, $current);
            }, sub { manual_probe($s) }, 0);
            return;
        }
        sleep .1
    }
    fail('manual exec identity timeout');
}


# ==========================================================================
# 09. Service adapters and service policy
# ==========================================================================

sub checked_unit {
    my ($r) = @_;
    my $v = unit_info($r, transaction_unit_name($r));
    my $problem = unit_definition_error($v, $r);
    fail("unit $r changed or unconfirmed: $problem") if length $problem;
    fail("unit $r changed or unconfirmed") unless same($v->{unit_sha},
        $j->{services}{$r}{unit_sha});
    my $mode = $j->{services}{$r}{kill_mode};
    fail("unit $r KillMode changed since preflight")
        if defined($mode) && ($v->{KillMode}//'') ne $mode;
    return $v;
}

sub adapter_state {
    my ($r) = @_;
    if ($j && ($j->{services}{$r}{kind}//'') eq 'idle') {
        my $v = unit_info($r, transaction_unit_name($r));
        fail("previously inactive service changed: $r") unless $v->{ok} && unit_stopped($v);
        return 0;
    }
    if (($j && ($j->{services}{$r}{kind}//'') eq 'manual')) {
        manual_unit_safe($j->{services}{$r});
        return manual_process($j->{services}{$r})?1:0
    }
    return scalar(fixture_pids($r))?1:0 if $fixture && !$systemd_fixture;
    my $v = checked_unit($r);
    if (($j->{state}//'') eq 'ROLLING_BACK' && defined $readiness_deadline) {
        my $end=monotonic_now()+5;
        $end=$readiness_deadline if $readiness_deadline<$end;
        while (!unit_stopped($v) && !($v->{confirmed} && ($v->{ActiveState}//'') eq 'active')
            && ($v->{ActiveState}//'') =~ /\A(?:activating|deactivating|active)\z/ && monotonic_now()<$end) {
            sleep .25; $v=checked_unit($r);
        }
    }
    return 0 if unit_stopped($v);
    unless ($v->{confirmed} && ($v->{ActiveState}//'') eq 'active') {
        print STDERR "SERVICE STATE $r ".unit_state_details($v)."\n";
        fail("unknown unit state $r");
    }
    return 1;
}

sub unit_state_details {
    my ($v)=@_;
    return join(' ',map { $_.'='.($v->{$_}//'') }
        qw(ActiveState SubState MainPID pid_start InvocationID ActiveEnterTimestampMonotonic Result confirmed));
}

# A failed candidate may be between systemd automatic restart attempts. Only
# cancel a scheduled restart of the exact unchanged unit, with empty cgroup.
# Deactivating units are allowed to finish. Never stop an unidentified process.
sub rollback_unit_for_stop {
    my ($r,$v)=@_;
    return $v unless ($j->{state}//'') eq 'ROLLING_BACK';
    my $end=monotonic_now()+10;
    while (!unit_stopped($v)) {
        return $v if ($v->{ActiveState}//'') eq 'active' && $v->{confirmed};
        if (($v->{ActiveState}//'') eq 'activating' && ($v->{SubState}//'') eq 'auto-restart'
            && defined($v->{MainPID}) && $v->{MainPID} eq '0' && !keys %{unit_members($v)}) {
            print STDERR "ROLLBACK cancel scheduled restart $r ".unit_state_details($v)."\n";
            run('timeout','90','systemctl','stop',transaction_unit_name($r));
            $v=checked_unit($r);
            fail("scheduled restart not cancelled $r") unless unit_stopped($v);
            return $v;
        }
        last if monotonic_now()>=$end;
        last unless ($v->{ActiveState}//'') =~ /\A(?:activating|deactivating|active)\z/;
        sleep .25;
        $v=checked_unit($r);
    }
    return $v;
}

sub adapter_stop {
    my ($r) = @_;
    if ($j && ($j->{services}{$r}{kind}//'') eq 'idle') {
        adapter_state($r);
        return;
    }
    if (($j && ($j->{services}{$r}{kind}//'') eq 'manual')) {
        manual_stop($j->{services}{$r});
        return
    }
    if ($fixture && !$systemd_fixture) {
        worker_stop($r);
        return
    }
    fail('live disabled') unless LIVE_ENABLED || $systemd_fixture;
    systemd_fixture_guard($r) if $systemd_fixture;
    my $v = checked_unit($r);
    if ($j->{state} eq 'STOPPING') {
        if ($j->{services}{$r}{initial}) {
            fail("unit changed since preflight: $r") unless $v->{confirmed}
                && ($v->{ActiveState}//'') eq 'active'
                && unit_identity($v) eq ($j->{services}{$r}{initial_identity}//'')
        }
        else {
            fail("inactive unit changed since preflight: $r")
                unless ($v->{ActiveState}//'') eq 'inactive' && unit_stopped($v)
        }
    }
    $v=rollback_unit_for_stop($r,$v);
    return if unit_stopped($v);
    fail("unsafe active identity $r") if $v->{ActiveState} eq 'active' && !$v->{confirmed};
    fail("unsafe transition $r") unless $v->{ActiveState} eq 'active' && $v->{confirmed};
    my $problem = unit_stop_error($v, $r);
    fail("$r: $problem") if length $problem;
    run('timeout', '90', 'systemctl', 'stop', transaction_unit_name($r));
    my $after = checked_unit($r);
    unless (unit_stopped($after)) {
        my @remaining = sort {$a <=> $b} keys %{unit_members($after)};
        fail("unit still running or not quiescent $r; remaining cgroup PIDs: "
            .(@remaining ? join(', ', @remaining) : '(none detected)'));
    }
}

sub adapter_start {
    my ($r) = @_;
    if (($j && ($j->{services}{$r}{kind}//'') eq 'manual')) {
        my $service = $j->{services}{$r};
        manual_start($service);
        my $p = manual_process($service) or fail('manual process disappeared after startup');
        return manual_readiness_identity($service, $p);
    }
    if ($fixture && !$systemd_fixture) {
        worker_start($r);
        return
    }
    fail('live disabled') unless LIVE_ENABLED || $systemd_fixture;
    systemd_fixture_guard($r) if $systemd_fixture;
    if (adapter_state($r)) {
        my $v = checked_unit($r);
        fail("unit changed before startup verification $r") unless $v->{confirmed};
        return unit_identity($v);
    }
    run('timeout', $startup_timeout, 'systemctl', 'start', transaction_unit_name($r));
    my $end = monotonic_now()+$startup_timeout;
    while (monotonic_now() < $end) {
        my $v = checked_unit($r);
        return unit_identity($v) if $v->{confirmed} && $v->{ActiveState} eq 'active';
        last if ($v->{ActiveState}//'') eq 'failed';
        sleep .25
    }
    fail("unit not running $r");
}

sub quiescent {
    for my $r (@stop) {
        next unless $j->{services}{$r}{exists};
        fail("writer $r still active") if adapter_state($r)
    }
    my $tw = tree_work();
    require_no_unknown_writers({}, $root, "$tw/old", "$tw/candidate", "$tw/failed");
}

# An update or restore preserves the observed running state of every role.
# Installation of a unit is not authorization to start it.
sub service_desired {
    my ($exists, $active) = @_;
    return $exists && $active ? 1 : 0;
}

sub service_observation_key {
    my ($view) = @_;
    my %state;
    for my $r (@start) {
        my $o = $view->{roles}{$r};
        my $v = $o->{unit_info};
        $state{$r} = {state => $o->{state}, after => $o->{after}, unit => $o->{unit},
            manual => $o->{manual} ? manual_probe_identity($o->{process}) : undef,
            guard => $o->{manual_unit_guard}, unit_identity => $v ? unit_identity($v) : undef,
            unit_sha => $v ? $v->{unit_sha} : undef, kill_mode => $v ? $v->{KillMode} : undef};
    }
    return $json->encode(\%state);
}

sub service_plan {
    my ($observed_probes) = @_;
    my %s;
    if ($fixture && !$systemd_fixture) {
        my $cfg = $json->decode(read_file("$base/services.json"));
        my %known;
        for my $r (@stop) {
            my $exists = $cfg->{$r}?1:0;
            my @p = fixture_pids($r);
            fail("unexpected worker $r") if @p>1 || (!$exists && @p);
            $known{$_->{pid}} = $_->{start} for @p;
            my $active = @p?1:0;
            $s{$r} = {exists => $exists, initial => $active,
                desired => service_desired($exists, $active)}
        }
        if (-f "$base/manual-seed.json") {
            fail('manual fixture requires explicit launch directory')
                unless $manual_launch_dir eq "$root/perl";
            my $seed = $json->decode(read_file("$base/manual-seed.json"));
            my $p = manual_process($seed) or fail('initial fixture manual process missing');
            $s{spider} = manual_contract($p, $seed->{probe});
            $known{$p->{pid}} = $p->{start};
        }
        require_no_unknown_writers(\%known, $root);
    } else {
        my $view = ui_services();
        fail(join('; ', @{$view->{block}})) if @{$view->{block}};
        if ($approved_services) {
            fail('service state or identity changed since confirmation; review again')
                unless service_observation_key($view) eq service_observation_key($approved_services);
        }
        my $probes = $observed_probes // $approved_probes // read_probes();
        for my $r (@stop) {
            my $o = $view->{roles}{$r};
            if ($o->{manual}) {
                fail("manual functional probe required for $r") unless $probes->{$r};
                local $manual_launch_dir = "$root/perl";
                $s{$r} = manual_contract($o->{process}, $probes->{$r}, $r);
                $s{$r}{unit_load} = $o->{manual_unit_guard}{load};
                $s{$r}{unit_name} = $o->{unit};
                $s{$r}{unit_sha} = $o->{manual_unit_guard}{sha};
                next;
            }
            my $v = $o->{unit_info};
            if (!$v) {
                $s{$r} = {exists => 0, initial => 0, desired => 0};
                next;
            }
            my $active = !$o->{inactive};
            if ($r eq 'spider' && $active && ($j->{normalize_update} || $j->{normalize_restore})) {
                my $id = identity_unit($v);
                fail('DXSpider service account changed since identity confirmation') unless $id
                    && $id->[0] == $owner && $id->[1] == $group;
            }
            if ($active) {
                fail("functional probe required for $r") unless $probes->{$r};
                probe_unit($r, $probes->{$r}, $v);
            }
            $s{$r} = {exists => 1, initial => $active?1:0, desired => $active?1:0,
                kind => $active?'systemd':'idle', unit_name => $v->{name}, unit_sha => $v->{unit_sha},
                initial_pid => $v->{MainPID}, initial_start => $v->{pid_start},
                initial_identity => unit_identity($v), kill_mode => $v->{KillMode},
                probe => $probes->{$r}};
        }
    }
    return \%s;
}

# ==========================================================================
# 10. Transaction preparation, activation and rollback
# ==========================================================================

sub prepare {
    fail('existing journal; inspect/recover/archive; do not overwrite')
        if exists_path("$work/journal.json");
    my @urls = source_urls();
    my $primary = $normalize_update ? undef : remote_head($urls[0], $branch);
    if (!$normalize_update && (eval { revision_status($root, $primary, undef) } // '') eq 'UP_TO_DATE') {
        print "UP_TO_DATE $primary branch=$branch; no clone, copy or service actions; local files unchanged\n";
        return
    }no_mounts($root);
    tools_check();
    configure_tmp();
    for my $p (@persistent) {
        fail("missing/unsafe $p") unless -d "$root/$p" && !-l "$root/$p"
    }
    fail('missing or unsafe DXVars.pm') unless -f "$root/local/DXVars.pm"
        && !-l "$root/local/DXVars.pm";
    if ($normalize_update) { normalization_preflight($root, $backup); }
    else { owner_tree_preflight($root); }
    my $dirty = installed_git_changes($root);
    if (length($dirty)) {
        print "LOCAL CHANGES outside persistence: ",
            $dirty eq 'NO_GIT'?'not a Git checkout':$json->encode([split /\0/, $dirty]), "\n";
        fail('explicit --accept-local-changes required; local program changes will not migrate') unless $allow_dirty
    }
    capacity(1);
    $j = {version => 1, root => $root, fixture => $fixture?1:0,
        systemd_fixture => $systemd_fixture?1:0,
        branch => $branch, old_id => ident($root), backup => $backup?1:0, reserve => $reserve,
        source_policy => 'retain-original', owner => $owner, group => $group};
    $j->{home_layout} = 1 if $home_fs;
    $j->{cleanup_policy} = 1 unless $fixture;
    $j->{normalize_update} = 1 if $normalize_update;
    if (!$normalize_update && $dirty !~ /\A(?:NO_GIT|UNREADABLE_GIT)\z/) {
        my $fingerprint = eval { local_fingerprint($root, $dirty) };
        $j->{dirty_sha} = $fingerprint if defined $fingerprint;
    }
    checkpoint('PLANNED');
    stage_git();
    capacity(0);
    if (!$fixture || -f (tree_work()."/candidate/perl/DXVars.pm.issue")) {
        $j->{dxvars_plan}=dxvars_plan($root,tree_work()."/candidate");
    }
    checkpoint('STAGED');
    print "STAGED $j->{head} $j->{remote}\nWORKSPACE $work\n";
}

sub monotonic_now {
    return clock_gettime(CLOCK_MONOTONIC);
}

sub readiness_command_timeout {
    my ($limit) = @_;
    return $limit unless defined $readiness_deadline;
    my $remaining = $readiness_deadline-monotonic_now();
    return .001 if $remaining <= 0;
    return $remaining < $limit ? $remaining : $limit;
}

sub readiness_retryable {
    my ($error) = @_;
    return $error =~ /\AERROR: (?:no loopback listener for [a-z]+ port \d+|listener ownership snapshot changed: [a-z]+ port \d+|functional probe failed for [a-z]+)\n\z/;
}

# Identity and unit checks are not retryable. Missing sockets and a functional
# response that has not arrived yet are normal during database initialization.
# Count stability only after a successful probe. Never accept after deadline.
sub wait_for_readiness {
    my ($label, $inspect, $probe, $stable) = @_;
    my $end = monotonic_now() + $startup_timeout;
    local $readiness_deadline = $end;
    my ($identity, $ready_since, $last_error);
    my $next_report = monotonic_now();
    while (monotonic_now() < $end) {
        my $current = $inspect->();
        fail("$label identity changed during readiness")
            if defined($identity) && $identity ne $current;
        $identity = $current;
        last if monotonic_now() >= $end;
        my $ok = eval { $probe->(); 1 };
        my $err = $@;
        if (!$ok) {
            die $err unless readiness_retryable($err);
            $last_error = $err;
            undef $ready_since;
        } else {
            my $after = $inspect->();
            fail("$label identity changed during probe") unless $after eq $identity;
            my $now = monotonic_now();
            $ready_since = $now unless defined $ready_since;
            return $identity if $now < $end && $now-$ready_since >= $stable;
        }
        if (monotonic_now() >= $next_report) {
            ui_event("Waiting for $label readiness (up to $startup_timeout seconds)");
            $next_report = monotonic_now()+10;
        }
        my $remaining = $end-monotonic_now();
        sleep($remaining < 1 ? $remaining : 1) if $remaining > 0;
    }
    fail("$label readiness timeout after $startup_timeout seconds".
        (defined($last_error) ? ": $last_error" : ''));
}

sub verify_started {
    my ($policy, $started) = @_;
    $started //= {};
    if (!$fixture || $systemd_fixture) {
        my $inspect = sub {
            my %ids;
            for my $r (@start) {
                my $s = $j->{services}{$r};
                next unless $s->{exists};
                my $active = adapter_state($r);
                fail("unexpected service state $r") unless $active == $s->{$policy};
                next unless $active;
                $ids{$r} = ($s->{kind}//'') eq 'manual'
                    ? manual_readiness_identity($s, manual_process($s))
                    : unit_identity(checked_unit($r));
                if (defined($started->{$r}) && $started->{$r} ne $ids{$r}) {
                    print STDERR "SERVICE IDENTITY $r startup=$started->{$r} observed=$ids{$r}\n";
                    fail("service restarted since startup $r");
                }
            }
            return $json->encode(\%ids);
        };
        my $probe = sub {
            for my $r (@start) {
                my $s = $j->{services}{$r};
                next unless $s->{$policy};
                if (($s->{kind}//'') eq 'manual') {
                    manual_probe($s);
                } else {
                    probe_unit($r, $s->{probe}, checked_unit($r));
                }
            }
        };
        # Four seconds of stable functional readiness, not four seconds
        # measured from systemctl start.
        wait_for_readiness('services', $inspect, $probe, 4);
        return;
    }
    # Real-runtime evidence uses actual cluster.pl, not synthetic .writer files.
    if ($fixture && !$systemd_fixture && $base eq '/lab' && -f '/lab/real-runtime.json') {
        fail('real-runtime fixture isolation guard') unless $root eq '/lab/live'
            && (readlink('/spider')//'') eq '/lab/live' && -f '/lab/.fixture'
            && (optional_read('/proc/1/cmdline') =~  /real-isolated-check\.pl/);
        my $s = $j->{services}{spider};
        fail('real-runtime fixture contract') unless ($s->{kind}//'') eq 'manual'
            && !$j->{services}{web}{exists} && !$j->{services}{admin}{exists};
        if ($s->{$policy}) {
            my $p = manual_process($s) or fail('real DXSpider not running');
            my $id = manual_probe_identity($p);
            for (1..5) {
                manual_probe($s);
                sleep 1;
                my $q = manual_process($s);
                fail('real DXSpider changed identity') unless $q && manual_probe_identity($q) eq $id
            }
        }
        else {
            fail('unexpected real DXSpider process') if manual_process($s)
        }
        return;
    }
    my %sizes;
    for my $r (@start) {
        next unless $j->{services}{$r}{exists};
        my $active = adapter_state($r);
        fail("unexpected worker state $r") unless $active == $j->{services}{$r}{$policy};
        next unless $active;
        my $p = "$root/local_data/$r.writer";
        $sizes{$r} = (-s $p) || 0
    }
    sleep .35;
    for my $r (keys %sizes) {
        fail("writer $r not functional") unless adapter_state($r)
            && ((-s "$root/local_data/$r.writer")
            || 0)>$sizes{$r};
        manual_probe($j->{services}{$r}) if ($j->{services}{$r}{kind}//'') eq 'manual'
    }
}

sub restore_policy {
    my ($policy) = @_;
    my %started;
    for my $r (@start) {
        next unless $j->{services}{$r}{exists};
        if ($j->{services}{$r}{$policy}) {
            $started{$r} = adapter_start($r);
        }  elsif (adapter_state($r)) {
            adapter_stop($r)
        }
    }
    verify_started($policy, \%started);
}

# The issue file is the contract of the staged commit. Only simple, flat
# configuration assignments are merged; never guess at arbitrary Perl code.
# Quoted strings and qw lists are consumed as tokens, not as source lines.
# Inspect references without evaluating the Perl configuration. Single-quoted
# strings and qw lists are literal; reject computed interpolation explicitly.
sub dxvars_value_refs {
    my ($value,$label)=@_;
    my %refs;
    my $name=qr/[A-Za-z_]\w*(?:::[A-Za-z_]\w*)*/;
    while ($value =~ /('(?:\\.|[^'\\])*'|"(?:\\.|[^"\\])*"|qw\s*\([^()]*\)|[\$\@%]$name)/gs) {
        my $token=$1;
        next if $token =~ /\A(?:'|qw\b)/;
        if ($token =~ /\A"/) {
            $token=substr($token,1,-1);
            $token =~ s/\\.//gs;
            $token =~ s/([\$\@])\{($name)\}/$1$2/g;
            fail("DXVars $label: computed interpolation requires manual review")
                if $token =~ /[\$\@]\{|[\$\@]$name(?:->|\[|\{)/;
            while ($token =~ /([\$\@]$name)/g) {my $k=$1;$k =~ s/^([\$\@%])main::/$1/;$refs{$k}=1;}
        } else { $token =~ s/^([\$\@%])main::/$1/;$refs{$token}=1; }
    }
    return \%refs;
}

sub dxvars_parse {
    my ($text, $label) = @_;
    my (%assign,%declared); my (@comments,@declarations); my $end; my $pos=0;
    my $name=qr/[A-Za-z_]\w*(?:::[A-Za-z_]\w*)*/;
    my $var=qr/[\$\@%]$name/;
    my $sq=qr/'(?:\\.|[^'\\])*'/s;
    my $dq=qr/"(?:\\.|[^"\\])*"/s;
    my $qw=qr/qw\s*\([^()]*\)/s;
    my $atom=qr/(?:$sq|$dq|$qw|[+-]?\d+(?:\.\d+)?|undef\b|$var)/;
    my $rhs=qr/(?:$atom|\(\s*(?:$atom\s*(?:(?:,|=>)\s*$atom\s*)*,?\s*)?\))/s;
    pos($text)=0;
    while (pos($text)<length($text)) {
        while ($text =~ /\G(?:\s+|(\#[^\n]*))/gc) {push @comments,$1 if defined $1;}
        last if pos($text)==length($text);
        $pos=pos($text);
        fail("DXVars $label: statements after final true value") if defined $end;
        if ($text =~ /\Gpackage\s+main\s*;/gc) {next;}
        if ($text =~ /\G(use\s+vars\s+$qw\s*;)/gc) {push @declarations,$1;next;}
        if ($text =~ /\G(our\s+($var)\s*;)/gc) {
            push @declarations,$1;my $k=$2;$k =~ s{^([\$\@%])main::}{$1};$declared{$k}=1;next;
        }
        if ($text =~ /\G1\s*;/gc) {$end=$pos;next;}
        if ($text =~ /\G((?:our\s+)?($var)\s*=\s*($rhs)\s*;)/gc) {
            my ($statement,$key,$value)=($1,$2,$3);
            $key =~ s/^([\$\@%])main::/$1/;
            fail("DXVars $label: duplicate assignment $key") if exists $assign{$key};
            $assign{$key}={statement=>$statement,value=>$value,offset=>$pos,refs=>dxvars_value_refs($value,$label)};
            next;
        }
        # Unknown statements may assign variables indirectly: do not guess.
        fail("DXVars $label: unsupported Perl configuration near line ".(1+(substr($text,0,$pos)=~tr/\n/\n/)).'; manual review required');
    }
    fail("DXVars $label: missing final 1;") unless defined $end;
    return {assign=>\%assign,declared=>\%declared,end=>$end,comments=>\@comments,declarations=>\@declarations};
}

sub dxvars_merge_text {
    my ($current,$issue)=@_;
    my $t=dxvars_parse($issue,'template');
    my $c=dxvars_parse($current,'current');
    my (@add,@custom,%replace,%before);
    my @tk=sort {$t->{assign}{$a}{offset}<=>$t->{assign}{$b}{offset}} keys %{$t->{assign}};
    my @ck=sort {$c->{assign}{$a}{offset}<=>$c->{assign}{$b}{offset}} keys %{$c->{assign}};
    for my $key (@tk) {
        my $ta=$t->{assign}{$key};
        if (my $ca=$c->{assign}{$key}) {
            # Keep the original RHS byte-for-byte, but retain declarations
            # introduced by the target template.
            my $statement=$ca->{statement};
            $statement="our $statement" if $ta->{statement}=~/\Aour\s/ && $statement!~/\Aour\s/;
            $replace{$key}=$statement;
            next;
        }
        fail("DXVars missing required site identity $key; manual review required")
            if $key =~ /\A\$(?:mycall|myalias|myname|root)\z/;
        my $statement=$ta->{statement};
        if ($key =~ /\A\$(?:myemail|mylocator|myqth)\z/) {$statement=($statement=~/\Aour\s/?'our ':'')."$key = '';";}
        if ($key =~ /\A\$(?:mylatitude|mylongitude)\z/) {$statement=($statement=~/\Aour\s/?'our ':'')."$key = undef;";}
        for my $existing (values %{$c->{assign}}) {
            fail("DXVars existing value depends on missing $key; manual review required") if $existing->{refs}{$key};
        }
        push @add,$key;$replace{$key}=$statement;
    }
    # Anchor site-only settings before their next surviving assignment,
    # preserving their original relative order where possible.
    my $anchor='';
    for my $key (reverse @ck) {
        if (exists $t->{assign}{$key}) {$anchor=$key;next;}
        unshift @custom,$key;
        unshift @{$before{$anchor}},$c->{assign}{$key}{statement};
    }
    my $merged=$issue;
    for my $key (reverse @tk) {
        my $ta=$t->{assign}{$key};
        my $prefix=$before{$key}?join("\n",@{$before{$key}})."\n":'';
        substr($merged,$ta->{offset},length($ta->{statement}),$prefix.$replace{$key});
    }
    # Preserve legacy declarations, and old comments not already present in
    # the target. Keep them separate from target documentation; never treat
    # a hash inside a quoted value as a comment.
    my $intermediate=dxvars_parse($merged,'reconstructed template');
    my %seen_decl=map {$_=>1} @{$intermediate->{declarations}};
    my @decl=grep {!$seen_decl{$_}++} @{$c->{declarations}};
    if (@decl) {
        my $at=@tk?$intermediate->{assign}{$tk[0]}{offset}:$intermediate->{end};
        for my $entry (values %{$intermediate->{assign}}) {$at=$entry->{offset} if $entry->{offset}<$at;}
        substr($merged,$at,0,join("\n",@decl)."\n");
    }
    $intermediate=dxvars_parse($merged,'reconstructed declarations');
    my $marker='# Preserved site configuration and comments (DXSpider Manager)';
    my %seen_comment=map {$_=>1} @{$intermediate->{comments}};
    my @comments=grep {$_ ne $marker && !$seen_comment{$_}++} @{$c->{comments}};
    my @tail=(@{$before{''}//[]},@comments);
    if (@tail) {substr($merged,$intermediate->{end},0,"\n$marker\n".join("\n",@tail)."\n\n");}
    my $check=dxvars_parse($merged,'reconstructed');
    for my $key (@ck) {
        my $old=$c->{assign}{$key};my $new=$check->{assign}{$key};
        fail("DXVars existing value changed $key") unless $new && $new->{value} eq $old->{value};
        for my $ref (keys %{$old->{refs}}) {
            next unless exists $c->{assign}{$ref};
            my $was=$c->{assign}{$ref}{offset}<$old->{offset};
            my $now=$check->{assign}{$ref}{offset}<$new->{offset};
            fail("DXVars reconstruction changes assignment dependency $key -> $ref; manual review required") if $was != $now;
        }
    }
    for my $key (@add) {
        my $new=$check->{assign}{$key};
        for my $ref (keys %{$new->{refs}}) {
            next unless exists $t->{assign}{$ref};
            fail("DXVars target default dependency changed $key -> $ref; manual review required")
                if ($t->{assign}{$ref}{offset}<$t->{assign}{$key}{offset}) != ($check->{assign}{$ref}{offset}<$new->{offset});
        }
    }
    return {text=>$merged,added=>\@add,preserved=>scalar(@ck),custom=>\@custom,rebuilt=>1};
}

sub dxvars_read_config {
    my ($path)=@_;
    my @st=lstat($path);
    fail('missing or unsafe DXVars configuration file') unless @st && S_ISREG($st[2]) && $st[3]==1
        && $st[7]<=1048576 && (realpath($path)//'') eq $path;
    my $text=read_file($path);
    fail('DXVars file changed during read') unless length($text)==$st[7];
    return $text;
}

sub dxvars_plan {
    my ($source,$candidate)=@_;
    my $old=dxvars_read_config("$source/local/DXVars.pm");
    my $issue=dxvars_read_config("$candidate/perl/DXVars.pm.issue");
    my $m=dxvars_merge_text($old,$issue);
    delete $m->{text};
    $m->{source_sha}=sha256_hex($old);
    $m->{issue_sha}=sha256_hex($issue);
    return $m;
}

sub dxvars_compile_text {
    my ($text)=@_;
    # -c executes BEGIN/use. Only the restricted grammar is accepted; compile
    # from a private pipe as a non-root account, including root-owned sites.
    # No config file, credentials or compiler diagnostics are published.
    pipe(my $rd,my $wr) or fail('DXVars syntax worker pipe');
    my $pid=fork(); fail('DXVars syntax worker fork') unless defined $pid;
    if (!$pid) {
        close $wr;
        if ($>==0) {
            my @pw=getpwnam('nobody');
            POSIX::_exit(125) unless @pw && $pw[2]>0 && $pw[3]>0;
            $)="$pw[3] $pw[3]"; $(=$pw[3];
            POSIX::_exit(125) unless POSIX::setgid($pw[3])==0 && POSIX::setuid($pw[2])==0;
            my $status=read_file('/proc/self/status');
            POSIX::_exit(125) unless $status =~ /^Uid:\s+$pw[2]\s+$pw[2]\s+$pw[2]\s+$pw[2]\s*$/m
                && $status =~ /^CapEff:\s+0+\s*$/m && $status =~ /^CapPrm:\s+0+\s*$/m;
        }
        chdir '/' or POSIX::_exit(125);
        open STDIN,'<&',$rd or POSIX::_exit(125);close $rd;
        open STDOUT,'>','/dev/null' or POSIX::_exit(125);
        open STDERR,'>&',\*STDOUT or POSIX::_exit(125);
        exec 'timeout','15',$^X,'-c','-' or POSIX::_exit(127);
    }
    close $rd;
    my ($written,$closed);
    {local $SIG{PIPE}='IGNORE';binmode $wr;$written=print {$wr} $text;$closed=close $wr;}
    my $waited=waitpid($pid,0);my $status=$?;
    fail('candidate DXVars Perl syntax check failed (review configuration)') unless $written && $closed && $waited==$pid && $status==0;
    return 1;
}

sub dxvars_candidate_normalize {
    my ($tree,$expected)=@_;
    return owner_file_call(sub {dxvars_candidate_normalize($tree,$expected)},1) if !$fs_child && $owner;
    my $file="$tree/local/DXVars.pm"; my $issue="$tree/perl/DXVars.pm.issue";
    my $before=dxvars_read_config($file);
    my $template=dxvars_read_config($issue);
    my $m=dxvars_merge_text($before,$template);
    fail('DXVars source or target template changed after preflight') if $expected &&
        (!same(sha256_hex($before),$expected->{source_sha}) || !same(sha256_hex($template),$expected->{issue_sha}));
    dxvars_compile_text($m->{text});
    my @st=lstat($file);
    if ($before ne $m->{text}) {
        # Only the isolated candidate is writable. Keep its inode and metadata
        # (ACL, xattrs, mode), and refuse hardlinks/symlinks above.
        sysopen my $h,$file,O_WRONLY|O_NOFOLLOW or fail('open candidate DXVars for update');
        my @opened=stat($h);
        fail('candidate DXVars identity changed before write') unless @opened && @st && $opened[0]==$st[0]
            && $opened[1]==$st[1] && $opened[3]==1 && S_ISREG($opened[2]);
        truncate($h,0) or fail('truncate candidate DXVars');
        binmode $h; print {$h} $m->{text} or fail('write candidate DXVars');
        $h->flush && $h->sync or fail('sync candidate DXVars');
        close $h or fail('close candidate DXVars');
        fail('candidate DXVars write verification failed') unless read_file($file) eq $m->{text};
    }
    fail('candidate DXVars changed during validation') unless dxvars_read_config($file) eq $m->{text};
    $m->{candidate_sha}=sha256_hex($m->{text});
    delete $m->{text};return $m;
}

# Recovery is intentionally separate from candidate modification: save the
# exact original configuration in the retained transaction, then replace the
# live configuration atomically, only while all writers are stopped.
sub dxvars_recovery_prepare {
    my ($tree,$saved)=@_;
    return owner_file_call(sub {dxvars_recovery_prepare($tree,$saved)},1) if !$fs_child && $owner;
    my $file="$tree/local/DXVars.pm";
    my $old=dxvars_read_config($file);
    my $issue=dxvars_read_config("$tree/perl/DXVars.pm.issue");
    my $m=dxvars_merge_text($old,$issue);
    dxvars_compile_text($m->{text});
    my $plan={before=>sha256_hex($old),after=>sha256_hex($m->{text}),issue=>sha256_hex($issue),added=>$m->{added}};
    if ($old ne $m->{text}) {
        if (exists_path($saved)) {
            fail('recovery DXVars original copy differs') unless dxvars_read_config($saved) eq $old;
        } else {
            atomic_write($saved,$old);
        }
        fail('recovery DXVars original copy verification failed') unless dxvars_read_config($saved) eq $old;
    }
    return $plan;
}

sub dxvars_recovery_apply {
    my ($tree,$saved,$plan)=@_;
    return owner_file_call(sub {dxvars_recovery_apply($tree,$saved,$plan)},1) if !$fs_child && $owner;
    my $file="$tree/local/DXVars.pm";
    my $current=dxvars_read_config($file);
    my $issue=dxvars_read_config("$tree/perl/DXVars.pm.issue");
    fail('recovery template changed') unless sha256_hex($issue) eq $plan->{issue};
    if ($plan->{before} eq $plan->{after}) {
        fail('recovery DXVars changed') unless sha256_hex($current) eq $plan->{before};
        dxvars_compile_text($current);
        return 1;
    }
    my $original=dxvars_read_config($saved);
    fail('recovery DXVars original copy changed') unless sha256_hex($original) eq $plan->{before};
    my $m=dxvars_merge_text($original,$issue);
    fail('recovery DXVars reconstruction changed') unless sha256_hex($m->{text}) eq $plan->{after};
    dxvars_compile_text($m->{text});
    return 1 if sha256_hex($current) eq $plan->{after}; # interrupted after rename
    fail('recovery DXVars changed outside transaction') unless sha256_hex($current) eq $plan->{before};
    require File::Temp;
    my ($fh,$tmp)=File::Temp::tempfile('.dxvars-recovery-XXXXXXXX',DIR=>dirname($file),UNLINK=>0);
    close $fh or fail('close recovery temporary file');
    my $ok=eval {
        # Preserve Unix metadata (including ACLs/xattrs) on the replacement.
        run('cp','--preserve=all','--',$file,$tmp);
        sysopen my $h,$tmp,O_WRONLY|O_NOFOLLOW or fail('open recovery temporary configuration');
        truncate($h,0) or fail('truncate recovery temporary configuration');
        binmode $h; print {$h} $m->{text} or fail('write recovery configuration');
        $h->flush && $h->sync or fail('sync recovery configuration');
        close $h or fail('close recovery configuration');
        fail('recovery temporary verification failed') unless dxvars_read_config($tmp) eq $m->{text};
        fail('recovery DXVars changed before replacement') unless dxvars_read_config($file) eq $current;
        rename($tmp,$file) or fail('activate recovered configuration');
        sync_dir(dirname($file));
        fail('recovery DXVars verification failed') unless dxvars_read_config($file) eq $m->{text};
        1;
    };
    my $e=$@; unlink($tmp) if -f $tmp && !-l $tmp;
    die $e unless $ok;
    return 1;
}

sub dxvars_recover_tree {
    my ($tw)=@_;
    return if ($j->{operation}//'update') eq 'backup';
    return if $fixture && !-f "$root/perl/DXVars.pm.issue";
    # A retry may find the original tree already active but not functional.
    # Stop exact associated services (including pending restarts) before edits.
    for my $r (@stop) {
        next unless $j->{services}{$r}{exists};
        adapter_stop($r);
    }
    quiescent(); no_mounts($root);
    fail('recovery tree identity changed') unless same(ident($root),$j->{old_id});
    my $saved="$tw/recovery-DXVars.pm.original";
    unless ($j->{recovery_dxvars}) {
        $j->{recovery_dxvars}=dxvars_recovery_prepare($root,$saved);
        checkpoint('ROLLING_BACK');
    }
    ui_event('Rebuilding recovered DXVars.pm from its own template');
    dxvars_recovery_apply($root,$saved,$j->{recovery_dxvars});
    $j->{recovery_dxvars_verified}=1;
    checkpoint('ROLLING_BACK');
    print 'RECOVERY DXVARS added='.join(',',@{$j->{recovery_dxvars}{added}})."\n";
    ui_event('[ OK ] Recovered DXVars.pm rebuilt and verified');
}

# A historical source is checked before rebuilding its isolated copy. The
# original restore digest remains recorded; the candidate digest is separate.
sub dxvars_restore_candidate {
    my ($candidate)=@_;
    return if $fixture && !-f "$candidate/perl/DXVars.pm.issue";
    my $other=manifest($candidate,':without-dxvars',@persistent);
    ui_event('Rebuilding restored DXVars.pm from its own template');
    my $m=dxvars_candidate_normalize($candidate);
    fail('restore data outside DXVars changed') unless manifest($candidate,':without-dxvars',@persistent) eq $other;
    $j->{dxvars_candidate_sha}=$m->{candidate_sha};
    $j->{dxvars_added}=$m->{added};
    $j->{restore_candidate_sha}=manifest($candidate,'.');
    ui_event('[ OK ] Restored DXVars.pm rebuilt and verified; '.scalar(@{$m->{added}}).' new defaults');
}


sub activate {
    fail('production activation disabled') unless $fixture || LIVE_ENABLED;
    my $tw = tree_work();
    my $normalize = $j->{normalize_update} && ($j->{operation}//'update') eq 'update';
    if ($normalize || $j->{normalize_restore}) { normalization_preflight($root, $j->{backup}); }
    else { owner_tree_preflight($root); }
    fail('not staged') unless $j->{state} eq 'STAGED';
    fail('source replaced') unless same(ident($root), $j->{old_id});
    fail('candidate replaced') unless same(ident("$tw/candidate"), $j->{new_id});
    fail('local changes changed after confirmation; review and prepare again') if defined($j->{dirty_sha})
        && local_fingerprint($root, installed_git_changes($root)) ne $j->{dirty_sha};
    if (($j->{operation}//'update') eq 'restore') {
        restore_candidate_check();
    } else {
        owner_file_call(sub {clean_git("$tw/candidate", $j->{head}, $j->{branch}, $j->{remote});
            return 1;
        });
        fail('staged Git version metadata changed')
        unless version_metadata_equal(version_identity("$tw/candidate"), $j->{git_version_metadata});
        # The operator approved this immutable commit and its local version tags.
        # A subsequent upstream advance does not invalidate the staged checkout.
    }
    $backup = $j->{backup};
    $reserve = $j->{reserve};
    no_mounts($root);
    configure_tmp();
    capacity(0);
    my $need_ssh = ($j->{operation}//'update') eq 'update';
    fail('required DXSpider runtime modules or DXSSH dependencies missing')
        if !$fixture && !runtime_modules($need_ssh);
    fail('candidate DXSSH gateway dependency check failed')
        if !$fixture && $need_ssh && !dxssh_gateway_check("$tw/candidate", as_owner());
    if (($j->{operation}//'update') eq 'update' && (!$fixture || -f "$tw/candidate/perl/DXVars.pm.issue")) {
        my $plan=dxvars_plan($root,"$tw/candidate");
        fail('DXVars configuration changed after staging; prepare again') if $j->{dxvars_plan}
            && $json->encode($plan) ne $json->encode($j->{dxvars_plan});
        $j->{dxvars_plan}=$plan;
    }
    ui_event('Checking rsync copy compatibility before stopping services');
    rsync_copy_preflight($normalize || $j->{normalize_restore});
    ui_event('Checking SQLite read-only engine before stopping services');
    sqlite_preflight(($j->{operation}//'update') eq 'restore'?"$tw/candidate":$root);

    if (($j->{operation}//'update') ne 'restore') {
        ui_event('Checking Git status compatibility before stopping services');
        git_status_preflight("$tw/candidate");
    }
    $j->{services} = service_plan();
    save_manual_environments();
    ui_event('Stopping services in dependency order');
    checkpoint('STOPPING');
    for my $r (@stop) {
        next unless $j->{services}{$r}{initial};
        $j->{intent} = "stop:$r";
        checkpoint('STOPPING');
        inject("stop-$r");
        ui_event("Stopping $r");
        adapter_stop($r);
        ui_event("[ OK ] $r stopped");
        $j->{intent} = "stopped:$r";
        checkpoint('STOPPING')
    }quiescent();
    no_mounts($root);
    no_mounts("$tw/candidate");
    if ($normalize || $j->{normalize_restore}) { normalization_preflight($root, $j->{backup}, 1); }
    else { owner_tree_preflight($root); }
    checkpoint('QUIESCENT');
    inject('crash-quiescent');
    capacity(0, 1);
    checkpoint('COPYING');
    my $candidate = "$tw/candidate";
    if (($j->{operation}//'update') eq 'restore') {
        restore_candidate_check();
        $j->{persist_sha} = manifest($candidate, @persistent);
        ui_event('Using the selected historical data; current tree retained until commit');
    } else {
        ui_event("Copying and verifying the six persistent directories");
        if ($normalize) {
            my $copy = copy_normalized_persistent($root, $candidate);
            $j->{source_persist_sha} = $copy->{source_sha};
            my $content = manifest($candidate, ':normalized-mode', @persistent);
            normalize_candidate_modes($candidate, 1);
            fail('persistent content changed during permission normalization')
                unless manifest($candidate, ':normalized-mode', @persistent) eq $content;
            $j->{persist_sha} = manifest($candidate, @persistent);
        } else {
            $j->{persist_sha} = copy_persistent($root, $candidate);
        }
        if (!$fixture || -f "$candidate/perl/DXVars.pm.issue") {
            $j->{source_persist_sha} //= $j->{persist_sha};
            ui_event('Rebuilding DXVars.pm from target template');
            my $other=manifest($candidate,':without-dxvars',@persistent);
            my $m=dxvars_candidate_normalize($candidate,$j->{dxvars_plan});
            fail('persistent data outside DXVars changed during compatibility check')
                unless manifest($candidate,':without-dxvars',@persistent) eq $other;
            $j->{dxvars_candidate_sha}=$m->{candidate_sha};
            $j->{dxvars_added}=$m->{added};
            $j->{persist_sha}=manifest($candidate,@persistent);
            print 'DXVARS preserved='.$m->{preserved}.' added='.join(',',@{$m->{added}})."\n";
            ui_event('[ OK ] DXVars.pm rebuilt and verified; '.scalar(@{$m->{added}}).' new defaults, '.scalar(@{$m->{custom}}).' site-specific assignments');
        }
    }
    quiescent();
    ui_event("Checking SQLite integrity");
    sqlite_check($candidate);
    fail('candidate persistence changed during validation') unless manifest($candidate,
        @persistent) eq $j->{persist_sha};
    if (($j->{operation}//'update') ne 'restore') {
        fail('original persistence changed after copy') unless manifest($root,
        @persistent) eq ($j->{source_persist_sha}//$j->{persist_sha});
        # Upstream data and nonpersistent source code must stay from the new HEAD.
        my $delta = local_changes($candidate);
        fail('new source code changed') if length $delta;
        fail('candidate Git revision changed') unless git_value($candidate, 'rev-parse',
        'HEAD') eq $j->{head} && git_value($candidate, 'symbolic-ref',
        'HEAD') eq "refs/heads/$j->{branch}" && git_value($candidate, 'config', '--get',
        'remote.origin.url') eq $j->{remote};
        run(git($candidate, 'fsck', '--full', '--no-dangling'));
        fail('candidate Git version metadata changed')
        unless version_metadata_equal(version_identity($candidate), $j->{git_version_metadata});
        unless ($normalize) {
            owner_file_call(sub {
                my @s = stat($root);
                chown($s[4], $s[5], $candidate) == 1 or fail('candidate root owner');
                chmod($s[2]&07777, $candidate) or fail('candidate root mode');
                return 1;
            });
        }
    } else {
        restore_candidate_check();
    }
    if ($backup) {
        my $b = backup_sizes($root, 1);
        my ($mb, $mn) = capacity_margin($b->{bytes}, $b->{inodes});
        capacity_check($b->{bytes}+$mb, $b->{inodes}+$mn, 1) if $fixture;
        ui_event('Creating additional backup');
        checkpoint('BACKING_UP');
        if ($fixture) {
            $j->{backup_sha} = owner_file_call(sub {
                mkdir("$tw/backup", 0700) or fail('backup mkdir');
                return copy_backup($root, "$tw/backup/spider");
            });
            sync_tree("$tw/backup");
        } else {
            my $base = sysop_backup_base();
            my $name = backup_zip_name(zip_revision($root));
            $j->{backup_path} = "$base/$name";
            $j->{backup_format} = 'zip-pax-v1';
            checkpoint('BACKING_UP');
            my $z = external_backup_zip($base,$name);
            $j->{backup_sha} = $z->{sha};
            $j->{backup_meta_sha} = $z->{meta_sha};
            $j->{backup_created} = $z->{created};
            checkpoint('BACKING_UP');
            ui_event("Additional backup: $j->{backup_path}");
        }
        $j->{backup_excluded_contents} = [@backup_empty];
    }
    $j->{old_sha} = manifest($root, '.');
    $j->{new_sha} = manifest($candidate, '.');
    sync_tree($candidate);
    sync_tree($root);
    checkpoint('PREPARED');
    inject('crash-prepared');
    quiescent();
    no_mounts($root);
    no_mounts($candidate);
    fail('original changed before activation') unless manifest($root, '.') eq $j->{old_sha};
    fail('source persistence no longer equals verified copy')
        if ($j->{operation}//'update') ne 'restore' && manifest($root,
        @persistent) ne ($j->{source_persist_sha}//$j->{persist_sha});
    ui_event('Activating candidate; retaining original');
    checkpoint('ACTIVATING');
    inject('rename-old');
    owner_file_call(sub {move_tree($root, "$tw/old"); return 1;});
    inject('old-renamed');
    inject('rename-new');
    owner_file_call(sub {move_tree($candidate, $root); return 1;});
    inject('new-renamed');
    fail('active identity mismatch') unless same(ident($root), $j->{new_id});
    fail('active manifest mismatch') unless manifest($root, '.') eq $j->{new_sha};
    fail('active persistence mismatch') unless manifest($root, @persistent) eq $j->{persist_sha};
    checkpoint('STARTING');
    my %started;
    for my $r (@start) {
        next unless $j->{services}{$r}{desired};
        $j->{intent} = "start:$r";
        checkpoint('STARTING');
        inject("start-$r");
        ui_event("Starting $r");
        $started{$r} = adapter_start($r);
        ui_event("[ OK ] $r process started; final readiness pending")
    }
    inject('crash-started');
    inject('verify');
    ui_event('Verifying functional service endpoints and revision');
    verify_started('desired', \%started);
    ui_event('[ OK ] Functional readiness verified');
    fail('active Git revision changed during service startup') unless git_value($root, 'rev-parse',
        'HEAD') eq $j->{head} && git_value($root, 'symbolic-ref',
        'HEAD') eq "refs/heads/$j->{branch}";
    fail('active Git version metadata changed')
        unless version_metadata_equal(version_identity($root), $j->{git_version_metadata});
    checkpoint('VERIFIED');
    sync_tree($root);
    checkpoint('COMMITTED');
    inject('committed');
    cleanup_committed_old();
    print "COMMITTED $j->{head}; original ", ($j->{cleanup_status}//'') eq 'DONE'?'removed':"retained at $tw/old", "\n";
}

# Cleanup is a separate, retryable post-commit phase. Never change COMMITTED
# into a rollback state because a deletion failed. Persist intent before rm.
sub cleanup_committed_old {
    return 1 unless $j->{cleanup_policy} && $j->{state} eq 'COMMITTED';
    return 1 if ($j->{cleanup_status}//'') eq 'DONE';
    return 0 unless LIVE_ENABLED;
    my $tw = tree_work();
    my $old = "$tw/old";
    my $ok = eval {
        fail('pending reconciliation') if ($j->{reconciliation}{status}//'') eq 'REVIEW_REQUIRED';
        fail('active identity changed') unless same(ident($root),$j->{new_id});
        fail('active and old identities overlap') if same($j->{new_id},$j->{old_id});
        if ($j->{backup}) {
            my $path = $j->{backup_path} // fail('missing external backup path');
            my $base = sysop_backup_base();
            if (($j->{backup_format}//'') eq 'zip-pax-v1') {
                fail('invalid external ZIP path') unless dirname($path) eq $base && manager_zip_name(basename($path));
                zip_verify_point({path=>$path,sha=>$j->{backup_sha},meta_sha=>$j->{backup_meta_sha}},undef,1);
            } else {
                fail('invalid external backup path') unless $path =~ m{^\Q$base\E/spider-\d{8}-\d{6}-[0-9a-f]{12}/spider$};
                owner_file_call(sub { verify_restore_point({path=>$path,kind=>'backup',sha=>$j->{backup_sha}}); return 1; },1);
            }
        }
        my $parent_id = ident($tw) // fail('cleanup parent missing');
        my $old_id = ident($old); # only ENOENT means absent; never swallow EACCES
        if (defined $old_id) {
            fail('old identity changed') unless same($old_id,$j->{old_id});
            no_mounts($old);
            require_no_unknown_writers({},$old);
            unless (($j->{cleanup_status}//'') eq 'IN_PROGRESS') {
                fail('old manifest changed after commit') unless manifest($old,'.') eq $j->{old_sha};
                $j->{cleanup_status} = 'IN_PROGRESS';
                checkpoint('COMMITTED');
            }
            owner_file_call(sub {
                fail('old identity changed before cleanup') unless same(ident($old),$j->{old_id});
                no_mounts($old);
                fail('cleanup parent identity changed') unless same(ident($tw),$parent_id);
                my $removed = eval { remove_candidate_part($old, 1); 1 };
                my $remove_error = $@;
                fail('cleanup parent identity changed after removal') unless same(ident($tw),$parent_id);
                if (!$removed) {
                    # A removal helper can report an error even when the target
                    # is gone. Only this bounded removal call may be reconciled;
                    # identity, mount and other safety failures remain fatal.
                    die $remove_error if defined ident($old);
                    print STDERR "CLEANUP removal diagnostic (tree absent): $remove_error";
                }
                fail('old tree remains after cleanup') if defined ident($old);
                sync_dir($tw);
                return 1;
            });
        } else {
            fail('old tree missing before recorded cleanup') unless ($j->{cleanup_status}//'') eq 'IN_PROGRESS';
        }
        # Verify independently in the supervisor. An inaccessible path is not
        # a missing tree, and a replaced parent must never certify completion.
        fail('cleanup parent identity changed') unless same(ident($tw),$parent_id);
        fail('old tree remains after cleanup') if defined ident($old);
        fail('active identity changed during cleanup') unless same(ident($root),$j->{new_id});
        sync_dir($tw);
        $j->{cleanup_status} = 'DONE';
        unless (eval { checkpoint('COMMITTED'); 1 }) {
            my $e = $@;
            $j->{cleanup_status} = 'IN_PROGRESS';
            die $e;
        }
        1;
    };
    if (!$ok) {
        my $e = $@;
        print STDERR "WARNING: committed cleanup pending: $e";
        ui_event('[WARNING] Committed; previous-tree cleanup pending (see technical log)');
        return 0;
    }
    ui_event('[ OK ] Temporary previous installation removed');
    return 1;
}

sub discard_interrupted_zip_part {
    return unless ($j->{backup_format}//'') eq 'zip-pax-v1';
    return root_backup_cleanup_warn() if ($j->{operation}//'') eq 'backup' && ($j->{root_backup}//0)==1;
    my $p=$j->{backup_path}//'';
    return unless length($p);
    my $ok=eval {
        my $base=sysop_backup_base(($j->{operation}//'') eq 'backup');
        fail('invalid interrupted ZIP destination') unless dirname($p) eq $base && manager_zip_name(basename($p));
        owner_file_call(sub {
            my $part="$p.partial";
            my @st=lstat($part);
            if(!@st) {fail("partial ZIP lstat: $!") unless $! == ENOENT; return 1;}
            fail('unsafe interrupted ZIP file') unless S_ISREG($st[2]) && $st[3]==1 && $st[4]==$owner
                && $st[5]==$group && ($st[2]&0777)==0600 && (realpath($part)//'') eq $part;
            fail('both published and partial ZIP exist; review manually') if exists_path($p);
            unlink($part) or fail("remove interrupted ZIP: $!");sync_dir($base);
            print "Unpublished partial ZIP removed: $part\n";return 1;
        },1);1;
    };
    print STDERR "WARNING: interrupted ZIP cleanup not completed: $@" unless $ok;
}
sub recover_tx {
    fail('production recovery disabled') unless $fixture || LIVE_ENABLED;
    require_interrupted_backup($j,$root) if replacement_boundary($root);
    my $state = $j->{state};
    my $tw = tree_work();
    if ($state eq 'COMMITTED') {
        fail('committed tree identity changed') unless same(ident($root), $j->{new_id});
        cleanup_committed_old();
        print "COMMITTED; no rollback\n";
        return
    }
    if ($state eq 'ROLLED_BACK') {
        fail('restored tree identity changed') unless same(ident($root), $j->{old_id});
        print "ROLLED_BACK; no action\n";
        return
    }
    if ($state eq 'PLANNED' || $state eq 'STAGED') {
        print "$state; no service actions or rename to recover\n";
        return
    }
    fail('unknown journal state')
        unless $state =~  /\A(?:STOPPING|QUIESCENT|COPYING|BACKING_UP|PREPARED|ACTIVATING|STARTING|VERIFIED|ROLLING_BACK|RECOVERY_REQUIRED)\z/;
    if (($j->{operation}//'') eq 'backup') {
        fail('backup recovery: installation identity changed')
            unless same(ident($root),$j->{old_id}) && same($j->{old_id},$j->{new_id});
        fail('backup recovery: unexpected replacement trees')
            if grep {exists_path("$tw/$_")} qw(old candidate failed);
        fail('missing initial service policy') unless ref($j->{services}) eq 'HASH';
        checkpoint('ROLLING_BACK');
        discard_interrupted_zip_part();
        restore_policy('initial');
        checkpoint('ROLLED_BACK');
        print "ROLLED_BACK; original service state restored; any published ZIP retained\n";
        return;
    }
    if (!-d $root) {

        fail('original tree identity unavailable') unless same(ident("$tw/old"), $j->{old_id});
        fail('missing real cluster.pl in original tree') unless -f "$tw/old/perl/cluster.pl"
            && !-l "$tw/old/perl" && !-l "$tw/old/perl/cluster.pl";
        my @st = stat("$tw/old/perl/cluster.pl");
        ($owner, $group) = @st[4, 5] unless $j->{normalize_update} || $j->{normalize_restore};
    }
    fail('missing initial service policy') unless ref($j->{services}) eq 'HASH';
    # Resolve actual directory identities first, including interruption between
    # rename and the following journal write. Never overwrite an unknown tree.
    my $live = ident($root);
    my $old = ident("$tw/old");
    my $cand = ident("$tw/candidate");
    my $failed = ident("$tw/failed");
    fail('unexpected old tree') if defined($old) && !same($old, $j->{old_id});
    fail('unexpected active tree') if defined($live) && !same($live, $j->{old_id})
        && !same($live, $j->{new_id});
    fail('unexpected candidate') if defined($cand) && !same($cand, $j->{new_id});
    fail('unexpected failed tree') if defined($failed) && !same($failed, $j->{new_id});
    fail('original missing or ambiguous') unless (same($live, $j->{old_id}) xor same($old,
        $j->{old_id}));
    checkpoint('ROLLING_BACK');
    if (defined($old)) {
        for my $r (@stop) {
            next unless $j->{services}{$r}{exists};
            adapter_stop($r)
        }quiescent();
        fail('old manifest mismatch') unless $j->{old_sha} && manifest("$tw/old",
            '.') eq $j->{old_sha};
        if (defined $live) {
            fail('failed destination occupied') if defined $failed;
            my $failed_persist = manifest($root, @persistent);
            $j->{reconciliation} = {status => ($failed_persist eq ($j->{persist_sha}//'')?'NO_PERSISTENCE_DRIFT':'REVIEW_REQUIRED'), baseline_sha => $j->{persist_sha}, failed_persist_sha => $failed_persist, failed_tree => "$tw/failed", policy => 'retain both; no automatic merge'};
            sync_tree($root);
            checkpoint('ROLLING_BACK');
            owner_file_call(sub {move_tree($root, "$tw/failed"); return 1;});
        } owner_file_call(sub {move_tree("$tw/old", $root); return 1;});
        fail('restored manifest mismatch') unless manifest($root, '.') eq $j->{old_sha};
    }
    fail('restored identity mismatch') unless same(ident($root), $j->{old_id});
    discard_interrupted_zip_part();
    dxvars_recover_tree($tw);
    restore_policy('initial');
    checkpoint('ROLLED_BACK');
    print (($j->{operation}//'') eq 'backup' ? "ROLLED_BACK; original service state restored; any published ZIP retained\n" : "ROLLED_BACK; candidate/failed data retained; no automatic merge\n");
    print "RECONCILIATION REVIEW_REQUIRED: failed tree contains persistence changes\n" if ($j->{reconciliation}{status}//'') eq 'REVIEW_REQUIRED';
}

# ==========================================================================
# 11. Manual lifecycle test fixtures
# ==========================================================================

sub fixture_manual_program {
    return <<'PERL';
#!/usr/bin/perl
use strict;use warnings;use IO::Socket::INET;use IO::Select;use Time::HiRes qw(sleep);
chdir '..' or die 'fixture chdir';
open my $f,'<','local_data/manual.port' or die $!;my $port=<$f>;close $f;chomp $port;
my $s=IO::Socket::INET->new(LocalAddr=>'127.0.0.1',LocalPort=>$port,Proto=>'tcp',Listen=>8,ReuseAddr=>1) or die $!;
my $sel=IO::Select->new($s);$SIG{TERM}=sub{print STDERR "fixture graceful TERM: changing metadata before exit\n";chdir '..' or die $!;$0='fixture-stopping';sleep .20;exit 0};$SIG{PIPE}='IGNORE';
open my $r,'<','REVISION' or die $!;my $rev=<$r>;close $r;chomp $rev;
while(1){open my $h,'>>','local_data/spider.writer' or die $!;print {$h} "$rev $$\n";close $h or die $!;
 if($sel->can_read(.08)){my $c=$s->accept();if($c){print {$c} 'login: ';sleep .04;close $c}}
}
PERL
}

sub fixture_manual_seed {
    my $gid = 0+$);
    chown($>, $gid, "$base/live/perl/cluster.pl") == 1 or fail("manual fixture owner");
    $fixture = 1;
    $root = validate_root("$base/live", 0);
    $work = "$base/.dxs-updater-live";
    $manual_launch_dir = "$root/perl";
    my $port_sock = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 1,
        Proto => 'tcp') or fail('fixture free port');
    my $port = $port_sock->sockport;
    close $port_sock;
    write_file("$root/local_data/manual.port", "$port\n");
    my $pid = fork();
    fail('fixture manual seed fork') unless defined $pid;
    if (!$pid) {
        setsid();
        chdir("$root/perl") or POSIX::_exit(1);
        open STDIN, '<', '/dev/null';
        open STDOUT, '>>', "$base/manual-seed.log";
        open STDERR, '>&', \*STDOUT;
        exec {$^X} $^X, './cluster.pl' or POSIX::_exit(127)
    }
    my $s;
    my $probe = {type => 'prompt', port => $port, expect => 'login: '};
    for (1..100) {
        my $p = proc_info($pid);
        if ($p && manual_launch_match($p)) {
            $s = eval{
                manual_contract($p, $probe)
            };
            last if $s
        }
        sleep .05
    }
    if (!$s) {
        kill 'TERM', $pid;
        waitpid($pid, 0);
        fail('fixture manual seed not ready')
    }
    write_file("$base/manual-seed.json", $json->encode($s));
    print "FIXTURE MANUAL SPIDER READY pid=$pid port=$port\n";
}

sub manual_selftest {
    path_check($base);
    fail('manual selftest forbidden path') if under($base, '/spider') || under($base, '/tmp')
        || under($base, '/var/tmp');
    fail('manual selftest existing base') if exists_path($base);
    fail('noncanonical parent') unless (realpath(dirname($base))//'') eq dirname($base);
    mkdir($base, 0700) or fail('manual test mkdir');
    my $top = $base;
    my $count = 0;
    my $check = sub{
        my ($ok, $s) = @_;
        fail("TEST $s") unless $ok;
        print "PASS $s\n";
        ++$count
    };
    my $cmd = sub{
        my ($b, $m, @a) = @_;
        system {$^X} $^X, $script, '--base', $b, '--mode', $m, '--branch', 'mojo', @a;
        return $? == -1?255:($?&127?128+($?&127):$?>>8)
    };
    for my $case (['manual-normal', '', 0, 'NEW'], ['manual-crash-before',
        'crash-manual-before-release', 73, 'OLD'], ['manual-crash-after',
        'crash-manual-after-release',
        73, 'OLD'], ['manual-verify-fail', 'verify', 1, 'OLD'], ['manual-stop-fail', 'stop-spider',
        1,
        'OLD']) {
        my ($name, $fault, $rc, $rev) = @$case;
        my $b = "$top/$name";
        my $live = "$b/live";
        my $w = "$b/.dxs-updater-live";
        my $ok = eval{
            $check->($cmd->($b, 'fixture-seed', '--fault', 'manual-spider') == 0, "$name seed");
            my $initial = $json->decode(read_file("$b/manual-seed.json"));
            $check->($cmd->($b, 'fixture-prepare') == 0, "$name prepare");
            if ($name eq 'manual-normal') {
                $check->($cmd->($b, 'fixture-update') != 0,
                    'manual launch without explicit directory blocked');
                $check->(proc_info($initial->{process}{pid})->{start} eq $initial->{process}{start},
                    'unapproved manual process not signaled');
            }
            my @args = ('--manual-launch-dir', "$live/perl");
            push @args, '--fault', $fault if length $fault;
            $check->($cmd->($b, 'fixture-update', @args) == $rc, "$name update exit $rc");
            if ($name =~ /\Amanual-crash-(before|after)\z/) {
                my $phase = $1;
                my $pre = $json->decode(read_file("$w/journal.json"));
                $check->($pre->{state} eq 'STARTING' && ($pre->{intent}//'') eq 'start:spider'
                    && same(ident($live), $pre->{new_id}) && same(ident("$w/old"), $pre->{old_id}),
                    "$name interruption occurred during candidate launch, not rollback");
                $check->(($pre->{services}{spider}{launch_pending}?1:0) == ($phase eq 'before'?1:0),
                    "$name launch release phase recorded");
            }
            $check->($cmd->($b, 'fixture-recover') == 0 && $cmd->($b, 'fixture-recover') == 0,
                "$name independent recovery twice");
            if ($name ne 'manual-stop-fail') {
                $check->(read_file("$b/manual-seed.log") =~ /fixture graceful TERM: changing metadata before exit/, "$name initial writer exited after changing process metadata");
            }
            my $j = $json->decode(read_file("$w/journal.json"));
            my $s = $j->{services}{spider};
            my $p = proc_info($s->{process}{pid});
            $check->(read_file("$live/REVISION") eq "$rev\n"
                && $j->{state} eq ($rev eq 'NEW'?'COMMITTED':'ROLLED_BACK'),
                "$name expected active revision and journal");
            $check->($p && $p->{start} eq $s->{process}{start} && $p->{cwd} eq $live
                && $p->{uid} == $initial->{uid} && $p->{gid} == $initial->{gid},
                "$name manual process identity and cwd");
            if ($name ne 'manual-stop-fail') {
                $check->($s->{process}{pid} != $initial->{process}{pid}
                    && $p->{session} == $p->{pid}
                    && $p->{tty_nr} == 0, "$name detached restart with new PID");
                $check->(readlink("/proc/$p->{pid}/fd/0") eq '/dev/null'
                    && readlink("/proc/$p->{pid}/fd/1") eq "$w/manual-spider.log",
                    "$name stdio protected outside live tree");
            }
            {local $base = $b; $fixture = 1; $root = $live; $work = $w; manual_probe($s);
                $check->(1, "$name verified actual login prompt with listener ownership");
                for my $r (qw(web admin)) {
                    $check->(scalar(fixture_pids($r)) == 1, "$name $r restored");
                }}
            $check->(-f "$live/local/record" && read_file("$live/local/record") eq "site-local\n",
                "$name persisted state");
            $check->(-d "$w/failed" && -f "$w/failed/local_data/spider.writer",
                "$name candidate data retained") if $name =~ /manual-(?:crash|verify)/;
            if ($name eq 'manual-normal') {
                $check->(-d "$w/old", 'manual original retained');
            }
            if ($name eq 'manual-verify-fail') {
                $check->($j->{reconciliation} && ($j->{reconciliation}{status}//'' ) eq 'REVIEW_REQUIRED',
                    'post-start persistence drift explicitly marked for review');
            }
            1;
        };
        my $err = $@;
        if (-f "$b/.fixture") {
            $cmd->($b, 'fixture-stop')
        }
        die $err unless $ok;
    }
    print "MANUAL TOTAL $count/$count PASS\nSAFETY fixture only; no real systemd actions or /spider mutation\n";
}


# ==========================================================================
# 12. Test fixtures and independent command entry points
# ==========================================================================

sub fixture_seed {
    path_check($base);
    fail('fixture location forbidden') if under($base, '/spider') || under($base, '/tmp')
        || under($base, '/var/tmp');
    fail('fixture base already exists') if exists_path($base);
    fail('noncanonical fixture parent') unless (realpath(dirname($base))//'') eq dirname($base);
    mkdir($base, 0700) or fail('fixture mkdir');
    write_file("$base/.fixture", random_token());
    my $repo = "$base/repo";
    mkdir($repo, 0700) or fail('repo mkdir');
    run('git', '-C', $repo, 'init', '-q');
    run('git', '-C', $repo, 'symbolic-ref', 'HEAD', "refs/heads/$branch");
    run('git', '-C', $repo, 'config', 'user.email', 'test@example.invalid');
    run('git', '-C', $repo, 'config', 'user.name', 'Updater fixture');
    for my $d ('perl', 'data', @persistent) {
        mkdir("$repo/$d", 0700) or fail("mkdir fixture $d")
    }
    write_file("$repo/perl/cluster.pl",
        $fault eq 'manual-spider'?fixture_manual_program():"#!/usr/bin/perl\nprint qq(old revision\\n);\n");
    write_file("$repo/data/upstream", "OLD DATA\n");
    write_file("$repo/REVISION", "OLD\n");
    for my $d (@persistent) {
        write_file("$repo/$d/record", "site-$d\n")
    }
    write_file("$repo/perl/systemd-fixture.pl", systemd_fixture_program())
        if $fault eq 'systemd-fixture';
    run('git', '-C', $repo, 'add', '.');
    run('git', '-C', $repo, 'commit', '-qm', 'old');
    run('git', 'clone', '-q', '--no-hardlinks', '--branch', $branch, $repo, "$base/live");
    for my $p ("$repo/REVISION", "$repo/data/upstream", "$repo/perl/cluster.pl") {
        unlink($p) or fail('fixture replace')
    }
    write_file("$repo/REVISION", "NEW\n");
    write_file("$repo/data/upstream", "NEW DATA\n");
    write_file("$repo/perl/cluster.pl",
        $fault eq 'manual-spider'?fixture_manual_program():"#!/usr/bin/perl\nprint qq(new revision\\n);\n");
    unlink "$repo/local/record" or fail('fixture record unlink');
    write_file("$repo/local/record", "UPSTREAM MUST NOT SURVIVE\n");
    write_file("$repo/filter/upstream-only", "must disappear\n");
    run('git', '-C', $repo, 'add', '.');
    run('git', '-C', $repo, 'commit', '-qm', 'new');
    my $r = "$base/live";
    write_file("$r/local/DXVars.pm", "1;\n");
    write_file("$r/local_data/name|with\nnewline", "content\x00\n");
    link("$r/local/record", "$r/filter/hardlink") or fail('hardlink fixture');
    symlink('../local/record', "$r/local_data/relative") or fail('relative link');
    symlink('/not/a/real/path', "$r/local_data/external") or fail('external link');
    run('touch', '-h', '-d', '@1700000000.123456789', "$r/local_data/external");
    chmod(0640, "$r/local/record") or fail('fixture permission');

    # Explicitly exercise extended metadata where tools are installed, without
    # making these tools dependencies of the updater itself.
    if (-x '/usr/bin/setfattr') {
        run('/usr/bin/setfattr', '-n', 'user.dxs_fixture', '-v', 'metadata', "$r/local/record");
        print "FIXTURE xattrs enabled\n"
    }
    if (-x '/usr/bin/setfacl') {
        run('/usr/bin/setfacl', '-m', 'u:12345:r--', "$r/local/record");
        print "FIXTURE ACL enabled\n"
    }
    if (eval{
        require DBI;
        require DBD::SQLite;
        1
    }) {
        my $cwd = realpath('.');
        chdir($r) or fail('fixture DB cwd');
        my $db = fixture_db_connect();
        $db->do('INSERT INTO events(stamp) VALUES (?)', undef, time);
        $db->disconnect;
        chdir($cwd) or fail('restore fixture cwd');
        write_file("$base/sqlite.enabled", "DBI\n");
        print "FIXTURE SQLite WAL writer enabled\n";
    }
    my $svc = {admin => 1, web => 1, spider => 1};
    $svc->{admin} = 0 if $fault eq 'absent-admin';
    write_file("$base/services.json", $json->encode($svc));
    if ($fault eq 'systemd-fixture') {
        print "FIXTURE READY $base (no workers)\n";
        return
    }
    if ($fault eq 'manual-spider') {
        fixture_manual_seed()
    } elsif ($fault ne 'inactive-spider') {
        worker_start('spider')
    }worker_start('web') unless $fault eq 'inactive-web';
    worker_start('admin') if $svc->{admin};
    print "FIXTURE READY $base\n";
}

sub fixture_context {
    fixture_marker($base);
    $fixture = 1;
    $root = validate_root("$base/live", $mode eq 'fixture-recover' || $mode eq 'fixture-inspect'
        || $mode eq 'systemd-fixture-cleanup');
    systemd_fixture_select();
}

sub setup_live {
    $fixture = 0;
    $root = validate_root($installation, $mode eq 'recover' || $mode eq 'inspect');
    fail('root required for host mutation') if $mode ne 'host-plan' && $> != 0;
    fail('pending clean installation requires recovery from Restore menu') if LIVE_ENABLED
        && $mode =~ /\A(?:prepare|update|recover|archive)\z/
        && install_pending_read(manager_state_directory(0));
}

sub inspect_tx {
    load_journal();
    print $json->pretty->encode($j);
    $json->pretty(0);
    my $tw = tree_work();
    for my $p ($root, map {"$tw/$_"} qw(old candidate failed backup)) {
        print "$p identity=", (ident($p)//'absent'), "\n"
    }
}

# Acknowledgement is distinct from recovery: the original is already live.
# The failed tree must still be the recorded candidate, stopped and unchanged.
sub reconciliation_digest {
    my $r = $j->{reconciliation};
    fail('no rolled-back transaction awaiting review') unless $j->{state} eq 'ROLLED_BACK'
        && ref($r) eq 'HASH' && ($r->{status}//'') =~ /\A(?:REVIEW_REQUIRED|REVIEW_ACKNOWLEDGED)\z/;
    my $tw = tree_work();
    fail('restored installation identity changed') unless same(ident($root), $j->{old_id});
    fail('failed tree identity changed') unless same(ident("$tw/failed"), $j->{new_id});
    require_no_unknown_writers({}, "$tw/failed");
    my $digest = manifest("$tw/failed", @persistent);
    fail('failed tree persistence changed since rollback; manual investigation required')
        unless same($digest, $r->{failed_persist_sha});
    return $digest;
}

sub reconciliation_report {
    my $digest = reconciliation_digest();
    my $tw = tree_work();
    # Comparison with the current live tree is informational, not a comparison
    # with an immutable pre-update baseline. Current data may change in flight.
    my $report = owner_file_call(sub {
        my @result;
        for my $d (@persistent) {
            my ($ok, $out) = capture_status('rsync', '-aHAXn', '--delete', '--checksum',
                '--itemize-changes', '--out-format=%i %n%L', '--', "$tw/failed/$d/", "$root/$d/");
            my @lines = grep {length} split /\n/, $out;
            print 'RECONCILIATION COMPARISON ', $d, ' complete=', $ok?1:0, "\n";
            print json_log_string($_), "\n" for @lines;
            my @sample = @lines > 5 ? @lines[0..4] : @lines;
            push @result, {dir => $d, count => scalar(@lines), complete => $ok?1:0,
                sample => \@sample};
        }
        return \@result;
    });
    fail('failed tree changed during review') unless same(reconciliation_digest(), $digest);
    return {digest => $digest, directories => $report};
}

sub reconciliation_acknowledge {
    my ($digest) = @_;
    fail('production reconciliation acknowledgement requires live confirmation')
        unless LIVE_ENABLED || $fixture;
    fail('reconciliation is not pending') unless $j->{reconciliation}{status} eq 'REVIEW_REQUIRED';
    fail('reviewed failed tree changed') unless same(reconciliation_digest(), $digest);
    $j->{reconciliation}{status} = 'REVIEW_ACKNOWLEDGED';
    $j->{reconciliation}{reviewed_at} = time;
    $j->{reconciliation}{reviewed_sha} = $digest;
    $j->{reconciliation}{review_policy} = 'operator acknowledged; retain both trees; no merge';
    checkpoint('ROLLED_BACK');
}

sub archive_tx {
    load_journal();
    my $state = $j->{state};
    fail('production reconciliation review required before another transaction') if !$fixture
        && ($j->{reconciliation}{status}//'') eq 'REVIEW_REQUIRED';
    if (($j->{reconciliation}{status}//'') eq 'REVIEW_ACKNOWLEDGED') {
        fail('acknowledged failed tree changed') unless same(reconciliation_digest(),
            $j->{reconciliation}{reviewed_sha});
    }
    fail('unresolved transaction must not be archived')
        unless $state =~  /\A(?:PLANNED|STAGED|COMMITTED|ROLLED_BACK)\z/;
    root_backup_cleanup_warn() if ($j->{operation}//'') eq 'backup' && ($j->{root_backup}//0)==1;
    my $expected = $state eq 'COMMITTED'?$j->{new_id}:$j->{old_id};
    fail('active tree identity changed') unless same(ident($root), $expected);
    fail('committed cleanup pending; original retained') if $state eq 'COMMITTED' && !cleanup_committed_old();
    my $dest = "$work-archive-".time.'-'.substr(random_token(), 0, 12);
    move_tree($work, $dest);
    print "ARCHIVED $state $dest; no data deleted\n";
    return $dest;
}

# Called only while holding the stable per-installation lock.
# A completed transaction may belong to a prior installation GID. Archive it
# using the *recorded* account, never by chowning the existing workspace.
# Retain the stable lock until archive_tx has verified state/tree/reconciliation.
sub archive_terminal_foreign_identity {
    my ($previous) = @_;
    return unless $previous;
    return if defined($previous->{owner}) && defined($previous->{group})
        && $previous->{owner} == $owner && $previous->{group} == $group;
    fail('different-account transaction requires recovery before UPDATE')
        unless defined($previous->{owner}) && defined($previous->{group})
        && ($previous->{state}//'') =~ /\A(?:STAGED|COMMITTED|ROLLED_BACK)\z/
        && ($previous->{reconciliation}{status}//'') ne 'REVIEW_REQUIRED';
    my ($target_owner,$target_group)=($owner,$group);
    my $archived;
    my $ok=eval {
        ($owner,$group)=@{$previous}{qw(owner group)};
        acquire(0);
        load_journal();
        fail('previous transaction changed before archival')
            unless $j->{state} eq $previous->{state}
            && $j->{owner} == $previous->{owner} && $j->{group} == $previous->{group}
            && ($j->{sequence}//0) == ($previous->{sequence}//0)
            && same($j->{old_id},$previous->{old_id})
            && same($j->{new_id},$previous->{new_id});
        $archived=archive_tx();
        1;
    };
    my $err=$@;
    close $lock if $lock;
    undef $lock;
    ($owner,$group)=($target_owner,$target_group);
    $j=undef;
    die $err unless $ok;
    return $archived;
}

sub rollover_workspace {
    return unless exists_path("$work/journal.json");
    my $archived = archive_tx();
    ensure_workspace(1);
    $j = undef;
    return $archived;
}

sub execute_transaction {
    $transaction_error = '';
    load_journal();
    my $ok = eval {
        local $SIG{INT} = sub {
            fail('interrupted')
        };
        local $SIG{TERM} = sub {
            fail('terminated')
        };
        activate();
        1
    };
    if (!$ok) {
        my $e = $@;
        $transaction_error = $e;
        print STDERR $e;
        if ($j->{state} !~ /\A(?:PLANNED|STAGED|COMMITTED)\z/) {
            my $r = eval {
                recover_tx();
                1
            };
            if (!$r) {
                my $err = $@;
                print STDERR "RECOVERY REQUIRED: $err";
                eval {
                    checkpoint('RECOVERY_REQUIRED')
                };
            }
        }
        return 1;
    }
    return 0;
}

sub do_update {
    my $status = execute_transaction();
    exit $status if $status;
}

sub do_recover {
    load_journal();
    my $ok = eval {
        recover_tx();
        1
    };
    if (!$ok) {
        my $e = $@;
        print STDERR "RECOVERY REQUIRED: $e";
        eval {
            checkpoint('RECOVERY_REQUIRED')
        }
        unless $j->{state} eq 'COMMITTED' || $j->{state} eq 'ROLLED_BACK';
        exit 1
    }
}

sub fixture_cleanup_workers {
    fixture_marker($base);
    worker_stop($_) for @stop;
    if (-f "$base/manual-seed.json") {
        $fixture = 1;
        $root = "$base/live";
        $work = "$base/.dxs-updater-live";
        my $s = $json->decode(read_file("$base/manual-seed.json"));
        if (-f "$work/journal.json") {
            $j = $json->decode(read_file("$work/journal.json"));
            $s = $j->{services}{spider} if $j->{services}
                && ($j->{services}{spider}{kind}//'') eq 'manual'
        }manual_stop($s)
    }
}

# ==========================================================================
# 13. Transaction regression tests
# ==========================================================================

sub selftest {
    path_check($base);
    fail('selftest location forbidden') if under($base, '/spider') || under($base, '/tmp')
        || under($base, '/var/tmp');
    fail('selftest base exists') if exists_path($base);
    fail('noncanonical parent') unless (realpath(dirname($base))//'') eq dirname($base);
    mkdir($base, 0700) or fail('selftest mkdir');
    my $top = $base;
    my $count = 0;
    my $check = sub {
        my ($ok, $s) = @_;
        fail("TEST $s") unless $ok;
        print "PASS $s\n";
        $count++
    };
    my $cmd = sub {
        my ($b, $m, @a) = @_;
        system {$^X} $^X, $script, '--base', $b, '--mode', $m, '--branch', 'mojo', '--reserve-gib',
            '0',
            @a;
        return $? == -1?255:($?&127?128+($?&127):$?>>8)
    };
    my @cases = (['normal', '', 0, 'NEW'], ['backup', '', 0, 'NEW'], ['inactive-web', '', 0, 'NEW'],
        ['inactive-spider', '', 0, 'NEW'], ['absent-admin', '', 0, 'NEW'], ['stop-fail', 'stop-web',
        1,
        'OLD'], ['copy-fail', 'copy', 1, 'OLD'], ['space-fail', 'space', 1, 'OLD'],
        ['rename-old-fail',
        'rename-old', 1, 'OLD'], ['rename-new-fail', 'rename-new', 1, 'OLD'], ['start-fail',
        'start-web', 1, 'OLD'], ['verify-fail', 'verify', 1, 'OLD'], ['crash-quiescent',
        'crash-quiescent', 73, 'OLD'], ['crash-prepared', 'crash-prepared', 73, 'OLD'],
        ['old-renamed',
        'old-renamed', 73, 'OLD'], ['new-renamed', 'new-renamed', 73, 'OLD'], ['sigkill',
        'sigkill-after-rename', 137, 'OLD'], ['crash-started', 'crash-started', 73, 'OLD'],
        ['committed', 'committed', 73, 'NEW']);
    for my $c (@cases) {
        my ($name, $f, $exit, $rev) = @$c;
        my $b = "$top/$name";
        my @seed = $name =~ /^(inactive-|absent-)/?('--fault', $name):();
        my $ok = eval {
            $check->($cmd->($b, 'fixture-seed', @seed) == 0, "$name seed writers and Git");
            if ($name eq 'backup') {
                for my $part (@backup_empty) {
                    make_path("$b/live/$part/deep");
                    write_file("$b/live/$part/deep/history", "excluded\n")
                }make_path("$b/live/local_data/log-extra");
                write_file("$b/live/local_data/log-extra/keep", "included\n");
                make_path("$b/live/local_data/dxhistory-archives");
                write_file("$b/live/local_data/dxhistory-archives/keep", "included\n");
            }
            my @opt = $name eq 'backup'?('--backup'):();
            $check->($cmd->($b, 'fixture-prepare', @opt) == 0, "$name prepare");
            if ($name eq 'normal') {
                my $l = "$b/.dxs-updater-live.lock";
                open my $lh, '>>', $l or fail('test lock');
                flock($lh, LOCK_EX|LOCK_NB) or fail('test lock acquire');
                $check->($cmd->($b, 'fixture-update') != 0,
                    'concurrent lock rejects second process');
                close $lh;
            }
            my @faults = length($f)?('--fault', $f):();
            my $rc = $cmd->($b, 'fixture-update', @faults);
            $check->($rc == $exit, "$name update exit=$rc expected=$exit");
            $check->($cmd->($b, 'fixture-recover') == 0 && $cmd->($b, 'fixture-recover') == 0,
                "$name independent recovery twice");
            my $live = "$b/live";
            $check->(read_file("$live/REVISION") eq "$rev\n", "$name active revision $rev");
            $check->(read_file("$live/data/upstream") eq "$rev DATA\n", "$name new data policy");
            $check->(read_file("$live/local/record") eq "site-local\n"
                && read_file("$live/local_data/name|with\nnewline") eq "content\x00\n"
                && !-e "$live/filter/upstream-only", "$name six trees preserved, strange name");
            my @a = lstat("$live/local/record");
            my @h = lstat("$live/filter/hardlink");
            $check->($a[1] == $h[1] && $a[0] == $h[0] && ($a[2]&07777) == 0640,
                "$name hardlinks and mode");
            $check->(-l "$live/local_data/external"
                && readlink("$live/local_data/external") eq '/not/a/real/path' && capture('stat',
                '-c',
                '%y', "$live/local_data/external") =~  /\.123456789 /,
                "$name symlink target and nanosecond mtime");
            my $jw = $json->decode(read_file("$b/.dxs-updater-live/journal.json"));
            $check->($jw->{state} eq ($rev eq 'NEW'?'COMMITTED':$name eq 'space-fail'?'STAGED':'ROLLED_BACK'), "$name durable state");
            if ($name eq 'backup') {
                $check->(-f "$b/.dxs-updater-live/backup/spider/REVISION"
                    && read_file("$b/.dxs-updater-live/backup/spider/REVISION") eq "OLD\n",
                    'additional backup retained');
                for my $part(@backup_empty) {
                    my $d = "$b/.dxs-updater-live/backup/spider/$part";
                    my @entries = glob("$d/*");
                    $check->(-d $d && !@entries, "backup $part empty");
                    $check->(-f "$live/$part/deep/history"
                        && -f "$b/.dxs-updater-live/old/$part/deep/history",
                        "$part preserved in active and rollback")
                }
                for my $part(qw(log-extra dxhistory-archives)) {
                    $check->(-f "$b/.dxs-updater-live/backup/spider/local_data/$part/keep",
                        "backup retains $part")
                }
            }
            if ($rev eq 'NEW') {
                $check->(-d "$b/.dxs-updater-live/old", "$name old retained")
            }
            if ($name eq 'crash-started' || $name eq 'start-fail' || $name eq 'verify-fail') {
                $check->(-d "$b/.dxs-updater-live/failed", "$name written candidate quarantined")
            }
            if (-f "$b/sqlite.enabled") {
                require DBI;
                require DBD::SQLite;
                my $db = DBI->connect("dbi:SQLite:dbname=$live/local_data/fixture.db", '', '',
                    {RaiseError => 1, PrintError => 0, sqlite_open_flags => 1});
                my ($rows) = $db->selectrow_array('SELECT count(*) FROM events');
                $db->disconnect;
                $check->($rows>0, "$name SQLite records readable")
            }
            local $base = $b;
            my $cfg = $json->decode(read_file("$b/services.json"));
            for my $r (@stop) {
                my $expected = $cfg->{$r} && !($r eq 'spider' && $name eq 'inactive-spider')
                    && !($r eq 'web' && $name eq 'inactive-web');
                $check->((fixture_pids($r)?1:0) == ($expected?1:0), "$name service policy $r")
            };
            1
        };
        my $err = $@;
        if (-f "$b/.fixture") {
            $cmd->($b, 'fixture-stop')
        }
        die $err unless $ok;
    }
    # Local changes and stale HEAD are pre-stop gates; workers stay running.
    my $b = "$top/local-changes";
    my $ok = eval{
        $check->($cmd->($b, 'fixture-seed') == 0, 'dirty fixture seed');
        write_file("$b/live/untracked-code", "local custom\n");
        $check->($cmd->($b, 'fixture-prepare') != 0, 'unapproved local changes blocked');
        $check->($cmd->($b, 'fixture-prepare', '--accept-local-changes') == 0,
            'explicit local changes acceptance');
        open my $fh, '>>', "$b/live/untracked-code" or fail('edit same dirty file');
        print {$fh} "changed\n";
        close $fh;
        $check->($cmd->($b, 'fixture-update') != 0,
            'changed contents with same dirty status blocked');
        local $base = $b;
        $check->(fixture_pids('spider') && fixture_pids('web') && fixture_pids('admin'),
            'preflight did not stop writers');
        1
    };
    my $e = $@;
    $cmd->($b, 'fixture-stop') if -f "$b/.fixture";
    die $e unless $ok;
    $b = "$top/unknown-writer";
    my $outside;
    $ok = eval{
        $check->($cmd->($b, 'fixture-seed') == 0, 'unknown writer fixture seed');
        $check->($cmd->($b, 'fixture-prepare') == 0, 'unknown writer prepare');
        $outside = fork();
        fail('unknown writer fork') unless defined $outside;
        if (!$outside) {
            open my $h, '>>', "$b/live/local_data/unmanaged.writer" or POSIX::_exit(10);
            $h->autoflush(1);
            print {$h} "ready\n";
            while (1) {
                print {$h} "external writer\n";
                sleep .1
            }
        }
        for (1..100) {
            last if -s "$b/live/local_data/unmanaged.writer";
            sleep .02
        }
        $check->($cmd->($b, 'fixture-update') != 0, 'unknown open-file writer blocked before stop');
        $check->(proc_info($outside), 'unrelated PID not signaled');
        local $base = $b;
        $check->(fixture_pids('spider') && fixture_pids('web') && fixture_pids('admin'),
            'managed services not stopped');
        1;
    };
    $e = $@;
    if ($outside) {
        kill 'TERM', $outside;
        waitpid($outside, 0)
    }
    $cmd->($b, 'fixture-stop') if -f "$b/.fixture";
    die $e unless $ok;
    $b = "$top/freshness";
    $ok = eval{
        $check->($cmd->($b, 'fixture-seed') == 0, 'freshness fixture seed');
        $check->($cmd->($b, 'fixture-prepare') == 0, 'freshness prepare');
        write_file("$b/repo/another-revision", "new remote revision\n");
        run('git', '-C', "$b/repo", 'add', '.');
        run('git', '-C', "$b/repo", 'commit', '-qm', 'advanced remote');
        my $staged = $json->decode(read_file("$b/.dxs-updater-live/journal.json"))->{head};
        $check->($cmd->($b, 'fixture-update') == 0, 'remote moved after staging; approved commit activated');
        $check->(git_value("$b/live", 'rev-parse', 'HEAD') eq $staged, 'approved immutable commit retained');
        local $base = $b;
        $check->(fixture_pids('spider') && fixture_pids('web') && fixture_pids('admin'),
            'services restored after approved commit');
        $check->($cmd->($b, 'fixture-archive') == 0, 'completed transaction archived without deletion');
        $check->($cmd->($b, 'fixture-prepare') == 0, 'new transaction after archive');
        $check->($cmd->($b, 'fixture-update') == 0, 'new HEAD activated after reprepare');
        1;
    };
    $e = $@;
    $cmd->($b, 'fixture-stop') if -f "$b/.fixture";
    die $e unless $ok;
    $b = "$top/fallback";
    $ok = eval{
        $check->($cmd->($b, 'fixture-seed') == 0, 'fallback fixture seed');
        run('git', 'clone', '-q', '--bare', '--no-hardlinks', "$b/repo", "$b/mirror");
        my $blob = capture('git', '-C', "$b/repo", 'rev-parse', 'HEAD:data/upstream');
        chomp $blob;
        my $obj = "$b/repo/.git/objects/".substr($blob, 0, 2).'/'.substr($blob, 2);
        unlink($obj) or fail('fixture corrupt primary object');
        $check->(defined remote_head("$b/repo", 'mojo'),
            'primary advertises branch despite missing object');
        $check->($cmd->($b, 'fixture-prepare') == 0, 'primary clone or fsck failure falls back');
        my $v = $json->decode(read_file("$b/.dxs-updater-live/journal.json"));
        $check->($v->{remote} eq "$b/mirror" && $v->{head} eq $v->{primary_head},
            'mirror matches advertised primary revision');
        $check->($cmd->($b, 'fixture-update') == 0, 'verified mirror activated');
        1;
    };
    $e = $@;
    $cmd->($b, 'fixture-stop') if -f "$b/.fixture";
    die $e unless $ok;
    print "TOTAL $count/$count PASS\nSAFETY fixture only; systemd and /spider untouched\n";
}

# Systemd integration harness. Runtime unit names are derived from the private
# fixture nonce, never from user input or from production unit names.

# ==========================================================================
# 14. Systemd integration tests
# ==========================================================================

sub systemd_fixture_select {
    return unless -f "$base/systemd-fixture.json";
    fail('systemd fixture requires root, dedicated base and systemd PID 1') unless $>==0 && $base =~ m{\A/root/dxs-updater-systemd-[A-Za-z0-9_-]+/[A-Za-z0-9_-]+\z} && optional_read('/proc/1/comm') eq "systemd\n";
    my $nonce = fixture_marker($base);
    my $cfg = $json->decode(read_file("$base/systemd-fixture.json"));
    fail('invalid systemd fixture config') unless ref($cfg) eq 'HASH'
        && ($cfg->{nonce}//'') eq $nonce
        && ref($cfg->{ports}) eq 'HASH' && ref($cfg->{exists}) eq 'HASH';
    for my $r (@stop) {
        fail('invalid fixture port') unless ($cfg->{ports}{$r}//0) =~ /\A\d+\z/
            && $cfg->{ports}{$r}>1023 && $cfg->{ports}{$r}<65536;
        fail('invalid fixture presence') unless defined($cfg->{exists}{$r})
            && $cfg->{exists}{$r} =~ /\A[01]\z/;
        $units{$r} = "dxs-updater-lab-$nonce-$r.service";
    }
    $systemd_fixture = $cfg;
}

sub systemd_unit_text {
    my ($r) = @_;
    my $p = $systemd_fixture->{ports}{$r};
    my $exe = realpath($^X);
    fail('unsafe Perl path') unless $exe =~ m{\A/[A-Za-z0-9_./-]+\z};
    return "[Unit]\nDescription=DXSpider updater isolated test $r\n[Service]\nType=simple\nUser=root\nGroup=root\nWorkingDirectory=$root\nExecStart=$exe $root/perl/systemd-fixture.pl $r $p\nKillMode=control-group\nTimeoutStopSec=10\nRestart=no\n";
}

sub systemd_fixture_guard {
    my ($r) = @_;
    fail('systemd fixture guard') unless $fixture && $systemd_fixture && $> == 0
        && $root eq "$base/live"
        && $units{$r} eq 'dxs-updater-lab-'.fixture_marker($base)."-$r.service";
    my $path = "/run/systemd/system/$units{$r}";
    my @s = lstat($path);
    fail('fixture unit file not owned/unchanged') unless @s && S_ISREG($s[2]) && $s[4] == 0
        && !($s[2]&0022) && read_file($path) eq systemd_unit_text($r);
    my $v = unit_info($r);
    fail('fixture effective unit is not the exact runtime unit')
        unless ($v->{FragmentPath}//'') eq $path
        && ($v->{ExecStart}//'') =~  /\Q$root\/perl\/systemd-fixture.pl\E/;
    # No drop-ins may change the fixture definition or introduce other actions.
    my $raw = capture('timeout', '10', 'systemctl', 'cat', $units{$r}, '--no-pager');
    $raw =~ s/\n+\z/\n/;
    fail('fixture effective definition changed') unless $raw eq "# $path\n".systemd_unit_text($r);
    return $v;
}

sub systemd_fixture_program {
    return <<'PERL';
use strict;use warnings;use IO::Socket::INET;use IO::Select;
my($role,$port)=@ARGV;die 'role' unless $role=~/\A(?:spider|web|admin)\z/;
my $s=IO::Socket::INET->new(LocalAddr=>'127.0.0.1',LocalPort=>$port,Proto=>'tcp',Listen=>8,ReuseAddr=>1) or die $!;
my $sel=IO::Select->new($s);$SIG{TERM}=sub{exit 0};$SIG{PIPE}='IGNORE';
open my $r,'<','REVISION' or die $!;my $rev=<$r>;close $r;chomp $rev;
while(1){open my $h,'>>',"local_data/$role.writer" or die $!;print {$h} "$rev $$\n";close $h or die $!;
 if($sel->can_read(.1)){my $c=$s->accept();next unless $c;$c->autoflush(1);if($role eq 'spider'){print {$c} 'login: '}else{my $title=$role eq 'admin'?'DXSpider Web Supervision':'DXSpider Web';my $body="<html><title>$title</title></html>";local $SIG{ALRM}=sub{die 'request timeout'};eval{alarm 2;while(<$c>){last if /^\r?\n$/}print {$c} "HTTP/1.0 200 OK\r\nContent-Length: ".length($body)."\r\n\r\n$body";};alarm 0;}close $c;}
}
PERL
}

sub systemd_fixture_seed_units {
    my ($initial, $exists) = @_;
    my @held;
    my %ports;
    for my $r (@stop) {
        my $sock = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 1,
            Proto => 'tcp') or fail('fixture port allocation');
        $ports{$r} = $sock->sockport;
        push @held, $sock
    }
    write_file("$base/systemd-fixture.json", $json->encode({nonce => fixture_marker($base),
        ports => \%ports, exists => $exists}));
    systemd_fixture_select();
    for my $r (@stop) {
        my $v = unit_info($r);
        fail('fixture unit name collision') unless $v->{ok} && ($v->{LoadState}//'') eq 'not-found'
            && unit_stopped($v) && !exists_path("/run/systemd/system/$units{$r}");
    }
    for my $r (@stop) {
        next unless $exists->{$r};
        write_file("/run/systemd/system/$units{$r}", systemd_unit_text($r));
    }
    close $_ for @held;
    run('timeout', '30', 'systemctl', 'daemon-reload');
    for my $r (@start) {
        next unless $initial->{$r};
        systemd_fixture_guard($r);
        run('timeout', '30', 'systemctl', 'start', $units{$r});
        my $ready = 0;
        for (1..40) {
            my $v = unit_info($r);
            if (eval{
                probe_unit($r, read_probes()->{$r}, $v);
                1
            }) {
                $ready = 1;
                last
            }
            sleep .25
        }
        fail("fixture service $r not ready") unless $ready;
    }
}

sub systemd_fixture_cleanup {
    systemd_fixture_select();
    my @created;
    for my $r (@stop) {
        next unless $systemd_fixture->{exists}{$r};
        my $path = "/run/systemd/system/$units{$r}";
        next unless exists_path($path);
        my @s = lstat($path);
        fail('cleanup refuses changed unit file') unless @s && S_ISREG($s[2]) && $s[4] == 0
            && !($s[2]&0022) && read_file($path) eq systemd_unit_text($r);
        my $v = unit_info($r);
        if (!($v->{ok} && ($v->{LoadState}//'') eq 'not-found' && unit_stopped($v))) {
            systemd_fixture_guard($r);
            run('timeout', '30', 'systemctl', 'stop', $units{$r});
            fail('fixture service not stopped') unless unit_stopped(unit_info($r));
        }
        push @created, $path;
    }
    for my $p (@created) {
        unlink $p or fail("remove fixture unit $p: $!")
    }
    run('timeout', '30', 'systemctl', 'daemon-reload') if @created;
    print "SYSTEMD FIXTURE CLEANUP OK $base\n";
}

sub systemd_selftest {
    fail('requires actual systemd PID 1, root, /run/systemd/system; no service actions performed')
        unless $> == 0 && optional_read('/proc/1/comm') eq "systemd\n" && -d '/run/systemd/system'
        && !-l '/run/systemd/system';
    my $top = $base;
    fail('use new /root/dxs-updater-systemd-UNIQUE base') unless $top =~ m{\A/root/dxs-updater-systemd-[A-Za-z0-9_-]+\z} && !exists_path($top);
    mkdir($top, 0700) or fail('systemd test base');
    my $count = 0;
    my $check = sub{
        my ($ok, $what) = @_;
        fail("TEST $what") unless $ok;
        print "PASS $what\n";
        ++$count
    };
    my $cmd = sub{
        my ($m, @a) = @_;
        system {$^X} $^X, $script, '--mode', $m, '--base', $base, @a;
        return $? & 127 ? 128+($? & 127) : $?>>8
    };
    for my $case ('normal', 'inactive-absent', 'verify-fail', 'crash-after-rename') {
        local $base = "$top/$case";
        my $ok = eval{
            $check->($cmd->('fixture-seed', '--fault', 'systemd-fixture') == 0, "$case seed");
            $fixture = 1;
            $root = validate_root("$base/live", 0);
            $systemd_fixture = undef;
            my %exists = (admin => 1, web => 1, spider => 1);
            my %initial = (admin => 1, web => 0, spider => 1);
            if ($case eq 'inactive-absent') {
                $exists{admin} = 0;
                $initial{admin} = 0;
                $initial{spider} = 0;
            }
            systemd_fixture_seed_units(\%initial, \%exists);
            $check->(1, "$case real systemd initial states and probes");
            $check->($cmd->('fixture-prepare') == 0, "$case Git prepare");
            my @fault = $case eq 'verify-fail'?('--fault',
                'verify'):$case eq 'crash-after-rename'?('--fault', 'new-renamed'):();
            my $expected = $case eq 'verify-fail'?1:$case eq 'crash-after-rename'?73:0;
            $check->($cmd->('fixture-update', @fault) == $expected, "$case update exit $expected");
            my $journal = "$base/.dxs-updater-live/journal.json";
            my $v = $json->decode(read_file($journal));
            if ($case eq 'crash-after-rename') {
                $check->($v->{state} eq 'ACTIVATING' && -d "$base/.dxs-updater-live/old",
                    "$case interruption at rename");
            }
            $check->($cmd->('fixture-recover') == 0 && $cmd->('fixture-recover') == 0,
                "$case independent recovery twice");
            $v = $json->decode(read_file($journal));
            my $new = $expected == 0;
            my $rev = $new?'NEW':'OLD';
            $check->($v->{state} eq ($new?'COMMITTED':'ROLLED_BACK')
                && read_file("$root/REVISION") eq "$rev\n", "$case final revision and journal");
            $check->(read_file("$root/local/record") eq "site-local\n"
                && read_file("$root/data/upstream") eq "$rev DATA\n",
                "$case persistent and upstream data");
            for my $r (@stop) {
                my $u = unit_info($r);
                my $want = $initial{$r};
                if (!$exists{$r}) {
                    $check->(($u->{LoadState}//'') eq 'not-found', "$case $r remains absent");
                    next
                }
                $check->($want?($u->{confirmed} && eval{
                    probe_unit($r, read_probes()->{$r}, $u);
                    1
                }):unit_stopped($u), "$case $r final service policy");
            }
            if ($case eq 'verify-fail') {
                $check->(-d "$base/.dxs-updater-live/failed"
                    && ($v->{reconciliation}{status}//'') eq 'REVIEW_REQUIRED',
                    "$case written candidate retained");
            }
            1;
        };
        my $err = $@;
        my $clean = eval{
            systemd_fixture_cleanup() if -f "$base/systemd-fixture.json";
            1
        };
        my $ce = $@;
        die "$err$ce" unless $ok && $clean;
    }
    print "SYSTEMD TOTAL $count/$count PASS\nSAFETY only nonce-named runtime units and isolated fixture trees; production activation disabled\n";
}


# ==========================================================================
# 15. Git preparation validation
# ==========================================================================

sub git_prepare_check {
    fail('Git check requires root-owned source on reference host') unless $> == 0 && $owner == 0;
    fail('new dedicated /root/dxs-updater-git-UNIQUE required') unless $base =~ m{\A/root/dxs-updater-git-[A-Za-z0-9_-]+\z} && !exists_path($base);
    fail('Git check must be outside source and on same filesystem') if under($base, $root)
        || (stat(dirname($base)))[0] != (stat($root))[0];
    tools_check();
    no_mounts($root);
    capacity(1);
    mkdir($base, 0700) or fail('Git check mkdir');
    $work = $base;
    configure_tmp();
    $j = {kind => 'git-only-validation', root => $root, branch => $branch, version => VERSION};
    checkpoint('PLANNED');
    stage_git();
    clean_git("$work/candidate", $j->{head}, $branch, $j->{remote});
    fail('Git check version metadata changed')
        unless version_metadata_equal(version_identity("$work/candidate"), $j->{git_version_metadata});
    fail('Git check HEAD changed') unless same(remote_head($j->{remote}, $branch), $j->{head});
    $j->{candidate_sha} = manifest("$work/candidate", '.');
    sync_tree("$work/candidate");
    checkpoint('STAGED');
    print "GIT PREPARE CHECK PASS $j->{head} $j->{remote}\nCANDIDATE $work/candidate\nSAFETY Git-only evidence; no runtime copy, service actions or production authorization\n";
}

# Operator interface. The existing engine remains the only mutation path.
# Preview never mutates the active installation; live operations require consent.
my ($ui_log, $ui_console, $ui_logpath);
my $ui_outcome = 'cancelled';
my %ui_label = (spider => 'DXSpider', web => 'DXWeb', admin => 'DXWeb Admin');

# ==========================================================================
# 16. Operator interface helpers and discovery
# ==========================================================================

sub ui_safe {
    my ($s) = @_;
    $s //= '';
    $s =~ s/([\x00-\x1f\x7f])/sprintf('\\x%02x',ord($1))/ge;
    return $s
}

sub ui_say {
    my ($s) = @_;
    if ($ui_console) {
        print {$ui_console} "$s\n"
    } else {
        print "$s\n"
    }
}

sub ui_screen_enabled {
    return -t STDIN && -t STDOUT && ($ENV{TERM}//'') ne '' && ($ENV{TERM}//'') ne 'dumb';
}

sub ui_section {
    my ($label, $clear) = @_;
    $clear = 1 unless defined $clear;
    print {$ui_log} "\n=== SCREEN: $label ===\n" if $ui_log;
    if ($clear && ui_screen_enabled()) {
        print "\e[2J\e[H", ("=" x 62), "\n DXSpider Manager ", VERSION, "\n", ("=" x 62), "\n";
        print LIVE_ENABLED ? " LIVE\n" : " PREVIEW - production actions disabled\n";
        my ($os) = optional_read('/etc/os-release') =~ /^PRETTY_NAME="?([^"\n]+)"?$/m;
        print " OS: ", ui_safe($os//'unknown'), " | Perl: $^V\n";
    }
    print "\n", ("-" x 62), "\n $label\n", ("-" x 62), "\n\n";
}

sub ui_event {
    my ($message) = @_;
    return unless $ui_console;
    print {$ui_log} "EVENT ", time, " $message\n" if $ui_log;
    if ($message =~  /^\[(?: OK |FAIL|WARNING|SKIPPED)\]/) {
        ui_result($message);
    }  else {
        ui_say("    $message");
    }
}

# A single console convention for visible results, including engine events.
sub ui_result {
    my ($message) = @_;
    print {$ui_log} "RESULT ", time, " $message\n" if $ui_log;
    my $styled = $message;
    my $terminal = $ui_console ? (-t $ui_console && ($ENV{TERM}//'') ne 'dumb'
        && length($ENV{TERM}//'')) : ui_screen_enabled();
    if ($terminal && !exists $ENV{NO_COLOR}) {
        my $color = $message =~ /^\[ OK \]/?32:$message =~ /^\[FAIL\]/?31:$message =~ /^\[WARNING\]/?33:36;
        $styled = "\e[${color}m$message\e[0m";
    }
    ui_say("\n  $styled\n");
}

sub ui_ask {
    my ($prompt, $default) = @_;
    print "\n", $prompt, defined($default)?" [$default]":'', ': ';
    my $s = <STDIN>;
    return undef unless defined $s;
    chomp $s;
    $s =~ s/\r$//;
    return length($s)?$s:$default;
}

sub ui_yes {
    my ($prompt, $default) = @_;
    while (1) {
        my $a = ui_ask($prompt, $default?'Y/n':'y/N');
        return undef unless defined $a;
        return $default if $a eq 'Y/n' || $a eq 'y/N';
        return 1 if $a =~ /\A(?:y|yes)\z/i;
        return 0 if $a =~ /\A(?:n|no)\z/i;
        print "Please enter y or n.\n"
    }
}

sub ui_installation {
    my ($p) = @_;
    return undef unless defined($p)&&$p=~m{^/} && $p!~/[\x00-\x1f\x7f]/;
    my $r = realpath($p);
    return undef unless defined($r) && $r ne '/' && -f "$r/perl/cluster.pl"
        && -f "$r/local/DXVars.pm"
        && !-l "$r/perl" && !-l "$r/perl/cluster.pl";
    return $r
}

# Discovery is evidence-based: exact conventional paths, actual account
# homes, explicit paths, a running cluster.pl, or a configured Spider unit.
# Never recurse into arbitrary project, backup or export.
my %ui_discovery_reason;
sub ui_standard_paths {
    my @p = ('/spider', '/root/spider', '/opt/spider', '/srv/spider', '/usr/local/spider');
    setpwent();
    while (my @pw = getpwent()) {
        my $h = $pw[7]//'';
        push @p,"$h/spider" if $h=~m{^/home/[^/]+$}
    }endpwent();
    return @p;
}

sub ui_unit_paths {
    if (LIVE_ENABLED) {
        my ($ok, $records) = service_catalogue();
        if ($ok) {
            return map {$_->[0]} grep {$_->[1] eq 'spider'} map {service_entry_points($_)} @$records;
        }
    }
    my ($ok, $list) = capture_status('timeout', '10', 'systemctl', 'list-unit-files',
        '--type=service',
        '--no-legend', '--no-pager');
    return () unless $ok;
    my %names = ($units{spider} => 1);
    for my $line(split /\n/, $list) {
        my ($n) = $line =~ /^\s*([A-Za-z0-9_.@-]+\.service)\s/;
        next unless defined($n) && $n =~ /dxspider/i && $n !~ /@\.service$/;
        $names{$n} = 1
    }
    my @paths;
    for my $name(sort keys %names) {
        my ($good, $o) = capture_status('timeout', '10', 'systemctl', 'show', $name, '--no-pager',
            '--property=LoadState,ExecStart,WorkingDirectory');
        next unless $good && $o =~ /^LoadState=loaded$/m;
        my ($exec) = $o =~ /^ExecStart=(.*)$/m;
        my ($cwd) = $o =~ /^WorkingDirectory=(.*)$/m;
        next unless defined($exec);
        while($exec=~m{(?:^|[\s=;])(/[^\s;{}]+?)/perl/cluster\.pl(?=[\s;\}]|$)}g) {
            push @paths, $1
        }
        if(defined($cwd)&&$exec=~m{(?:^|[\s=;])(?:\./)?cluster\.pl(?=[\s;\}]|$)}) {
            push @paths,$cwd,dirname($cwd) if $cwd=~m{^/}
        }
    }
    return @paths;
}

sub ui_discover {
    my (@extra) = @_;
    %ui_discovery_reason = ();
    my $add = sub{
        my ($p, $reason) = @_;
        my $r = ui_installation($p);
        return unless defined $r;
        $ui_discovery_reason{$r}{$reason} = 1;
        return $r
    };
    for my $p(ui_standard_paths()) {
        $add->($p, 'standard location')
    }
    $add->($installation, 'requested/default path');
    for my $p(@extra) {
        $add->($p, 'explicit scan path')
    }
    for my $p(ui_unit_paths()) {
        $add->($p, 'configured systemd unit')
    }
    for my $pid(all_pids()) {
        my $p = proc_info($pid) or next;
        next unless manual_candidate($p);
        next if isolated_foreign_process($p);
        my $a = $p->{argv}[-1];
        if($a=~m{^/.*?/perl/cluster\.pl$}) {
            $add->(dirname(dirname($a)), 'running DXSpider')
        } else {
            $add->($p->{cwd}, 'running DXSpider');
            $add->(dirname($p->{cwd}),'running DXSpider') if $p->{cwd}=~m{/perl$}
        }
    }
    return sort {($ui_discovery_reason{$b}{'running DXSpider'}//0)<=>($ui_discovery_reason{$a}{'running DXSpider'}//0) || ($a eq '/spider'?0:1)<=>($b eq '/spider'?0:1) || $a cmp $b} keys %ui_discovery_reason;
}

sub ui_choose {
    my (@r) = @_;
    return ui_choose_for('update', @r);
}

# A missing active tree is a valid recovery target only if its protected
# transaction journal identifies it. Never use a random missing path.
sub ui_recovery_path {
    my ($p) = @_;
    return undef unless defined $p;
    my $r = ui_installation($p);
    return $r if defined $r;
    if ($p eq '/spider' && -l $p) {
        my $target = readlink($p);
        return undef unless defined($target) && $target=~m{^/};
        $p = $target;
    }
    my $ok = eval {
        validate_root($p, 1);
        fail('active path exists but is not a configured node') if exists_path($p);
        my $layout = transaction_layout($p, undef);
        my $w = $layout->{work};
        protected_ancestors($w);
        my $v = protected_json("$w/journal.json");
        fail('no interrupted transaction for this path') unless ($v->{root}//'') eq $p
            && ($v->{state}//'') =~ /\A(?:STOPPING|QUIESCENT|COPYING|BACKING_UP|PREPARED|ACTIVATING|STARTING|VERIFIED|ROLLING_BACK|RECOVERY_REQUIRED)\z/ && same(ident($layout->{home}?"$w/trees/old":"$w/old"), $v->{old_id});
        1;
    };
    return $ok?$p:undef;
}

sub ui_choose_for {
    my ($action, @r) = @_;
    my $prompt = $action eq 'update'?'Select DXSpider installation to update':$action eq 'recovery'?'Select DXSpider installation for recovery':$action eq 'backup'?'Select DXSpider installation to back up':'Select DXSpider installation to inspect';
    while (1) {
        print "\nDXSpider installation candidates found: ", scalar(@r), "\n";
        for my $i(0..$#r) {
            my $p = $r[$i];
            my $reason = $ui_discovery_reason{$p}{'running DXSpider'}?'running':$ui_discovery_reason{$p}{'configured systemd unit'}?'systemd configured':$ui_discovery_reason{$p}{'interrupted transaction'}?'interrupted transaction':'';
            print '  [', $i+1, '] ', ui_safe($p), length($reason)?" ($reason)":'', "\n"
        }
        print "  [P] Enter another installation path\n  [Q] Return / quit\n";
        my $a = ui_ask($prompt, @r == 1?'1':undef);
        return undef if !defined($a) || $a =~ /^q$/i;
        return $r[$a-1] if $a =~ /\A[1-9]\d*\z/ && $a <= @r;
        if ($a =~ /^p$/i) {
            my $p = ui_ask('Absolute installation path', undef);
            return undef unless defined $p;
            my $r = $action eq 'recovery'?ui_recovery_path($p):ui_installation($p);
            return $r if $r;
            print "Not a configured DXSpider installation (requires perl/cluster.pl and local/DXVars.pm).\n"
        } else {
            print "Invalid selection.\n"
        }
    }
}

# The pending-install pointer is intentionally outside the installation and
# its staging area. It is never placed in an account-writable HOME.
sub manager_state_directory {
    my ($create) = @_;
    return manager_state_path('/var/log/dxs-manager', '/var/lib/dxs-manager',
        $create);
}

# New installations use a private state directory below /var/lib, not a
# system log directory that may legitimately be writable by the syslog group.
# Retain the old location when present: its lock and recovery pointer must
# not be split across two namespaces or silently abandoned.
sub manager_state_path {
    my ($legacy, $current, $create) = @_;
    fail('root required for manager operations') unless $> == 0;

    my @present;
    for my $dir ($legacy, $current) {
        my @st = lstat($dir);
        if (@st) {
            push @present, $dir;
        } elsif ($! != ENOENT) {
            fail("cannot inspect manager state location $dir: $!");
        }
    }
    fail("two manager state directories exist ($legacy and $current); "
        . 'review recovery state before proceeding; nothing moved')
        if @present > 1;

    my $p = @present ? $present[0] : $current;
    my $trusted = eval {
        if (@present) { protected_ancestors(dirname($p)); }
        else { ensure_protected_parents(dirname($p), $create); }
        1;
    };
    if (!$trusted) {
        my $error = $@;
        chomp $error;
        fail("manager state location $p is not trusted ($error); "
            . 'existing state must be reviewed; nothing moved') if @present;
        fail("no protected manager state location $p ($error)");
    }

    if (!@present) {
        return undef unless $create;
        mkdir($p, 0700) or fail("mkdir $p: $!");
        sync_dir(dirname($p));
    }
    my @s = lstat($p);
    fail("unsafe manager state directory $p") unless @s && S_ISDIR($s[2])
        && $s[4] == 0 && !($s[2]&0077);
    return $p;
}

# Missing system parents are not a security problem. Existing unsafe parents
# are. Create only missing directories under an already protected ancestor;
# never chmod/chown an existing system directory or follow a symbolic link.
# In read-only mode validate the nearest existing ancestor without writing.
sub ensure_protected_parents {
    my ($p, $create) = @_;
    path_check($p) unless $p eq '/';
    my @missing;
    my $q = $p;
    while (1) {
        my @st = lstat($q);
        last if @st;
        fail("cannot inspect protected directory $q: $!") unless $! == ENOENT;
        fail('root directory missing') if $q eq '/';
        unshift @missing, $q;
        $q = dirname($q);
    }
    protected_ancestors($q);
    return 1 unless $create;
    for my $d (@missing) {
        protected_ancestors(dirname($d));
        { local $!; my $old = umask(0022); my $ok = mkdir($d, 0755); my $err = "$!"; umask($old);
          fail("cannot create protected parent $d: $err") unless $ok || -d $d; }
        protected_ancestors($d);
        sync_dir(dirname($d));
    }
    return 1;
}

sub protected_ancestors {
    my ($p) = @_;
    while (1) {
        my @s = lstat($p);
        fail("untrusted protected directory $p") unless @s && S_ISDIR($s[2]) && $s[4] == 0
            && !($s[2]&0022);
        last if $p eq '/';
        $p = dirname($p);
    }
    return 1;
}

sub install_global_lock {
    my ($dir) = @_;
    protected_ancestors($dir);
    my $path = "$dir/install.lock";
    sysopen my $guard, $path, O_RDWR|O_CREAT|O_NOFOLLOW, 0600 or fail('install lock');
    my @st = stat($guard);
    fail('unsafe install lock') unless @st && S_ISREG($st[2]) && $st[3] == 1 && $st[4] == 0
        && !($st[2]&0077);
    fail('another installation or recovery is in progress') unless flock($guard, LOCK_EX|LOCK_NB);
    return $guard;
}

sub protected_json {
    my ($path) = @_;
    my @st = lstat($path);
    fail("unsafe durable record $path") unless @st && S_ISREG($st[2]) && $st[3] == 1 && $st[4] == 0
        && !($st[2]&0077) && $st[7]<1048576;
    my $v = $json->decode(read_file($path));
    fail('invalid durable record') unless ref($v) eq 'HASH';
    return $v;
}

sub install_pending_read {
    my ($dir) = @_;
    return undef unless defined $dir;
    protected_ancestors($dir);
    my $path = "$dir/pending-install.json";
    return undef unless exists_path($path);
    my $r = protected_json($path);
    fail('invalid pending installation pointer') unless ($r->{version}//0) == 1
        && ($r->{operation}//'') eq 'install' && ($r->{workspace_id}//'') =~ /\A[0-9]+:[0-9]+\z/;
    path_check($r->{destination}//'');
    path_check($r->{workspace}//'');
    fail('invalid installation workspace name')
        unless basename($r->{workspace}) =~ /\A\.dxs-install-[0-9]+-[0-9a-f]{12}\z/;
    protected_ancestors($r->{workspace});
    fail('pending workspace identity changed') unless same(ident($r->{workspace}),
        $r->{workspace_id});
    my @s = lstat($r->{workspace});
    fail('pending workspace has unsafe mode') if $s[2]&0066;
    return $r;
}

# Caller must hold install_global_lock throughout registration and publication.
sub install_pending_register {
    my ($dir, $prepared, $destination) = @_;
    fail('another installation requires recovery') if install_pending_read($dir);
    my $w = $prepared->{path};
    protected_ancestors($w);
    fail('installation workspace not private') if (lstat($w))[2]&0077;
    fail('invalid new installation workspace')
        unless basename($w) =~ /\A\.dxs-install-[0-9]+-[0-9a-f]{12}\z/;
    my $p = protected_json("$w/install-plan.json");
    fail('cannot register an unverified installation plan') unless ($p->{state}//'') eq 'STAGED'
        && ($p->{destination}//'') eq $destination
        && ($p->{operation}//'') eq 'install-preparation';
    my $record = {version => 1, operation => 'install', workspace => $w, workspace_id => ident($w),
        destination => $destination, created => time};
    atomic_write("$dir/pending-install.json", $json->encode($record)."\n");
    return $record;
}

sub install_pending_plan {
    my ($dir, $alias) = @_;
    my $r = install_pending_read($dir) or return;
    my $w = $r->{workspace};
    my $p = protected_json("$w/install-plan.json");
    fail('pending plan does not match pointer') unless ($p->{version}//0) == 1
        && ($p->{operation}//'') eq 'install-preparation'
        && ($p->{destination}//'') eq $r->{destination};
    fail('unexpected installation recovery state')
        unless ($p->{state}//'') =~ /\A(?:STAGED|ASSIGNING|ACTIVATING|PUBLISHED|DATABASE|DATABASE_READY|SERVICE_WRITING|SERVICE_PUBLISHED|SERVICE_STARTING|SERVICE_ENABLING|SERVICE_WITHDRAWING|INSTALL_COMMITTED|FAILED_RETAINED)\z/;
    if ($p->{state} ne 'STAGED' && !($p->{state} eq 'FAILED_RETAINED'
        && !defined($p->{candidate_id}))) {
        fail('invalid pending publication identity')
            unless ($p->{candidate_id}//'') =~ /\A[0-9]+:[0-9]+\z/ && ($p->{uid}//0)>0
            && ($p->{gid}//0)>0 && ($p->{alias}//'') eq $alias;
        my $layout = transaction_layout($p->{destination}, $p->{uid});
        fail('pending installation layout changed')
            unless $layout->{home} == ($p->{home_layout}//0);
        protected_ancestors(dirname($alias));
        if ($p->{home_layout} && $p->{state} ne 'ASSIGNING' && $p->{state} ne 'FAILED_RETAINED') {
            install_home_data_check($w, $p);
        }
        fail('recovery filesystem mismatch')
            unless (stat($w))[0] == (stat(dirname($p->{destination})))[0];
    }
    return ($r, $p);
}

# Do not discard the plan or its retained trees. Only remove the pointer to a
# verified terminal state, after syncing the journal.
sub install_pending_clear {
    my ($dir, $alias) = @_;
    my ($r, $p) = install_pending_plan($dir, $alias);
    return unless $r;
    fail('pending installation is not terminal')
        unless $p->{state} =~ /\A(?:INSTALL_COMMITTED|FAILED_RETAINED)\z/;
    my $dest = $p->{destination};
    my $w = $r->{workspace};
    if ($p->{state} eq 'INSTALL_COMMITTED') {
        fail('committed installation identity changed') unless same(ident($dest),
            $p->{candidate_id})
            && (realpath($alias)//'') eq $dest;
    } elsif (defined($p->{candidate_id})) {
        my @saved = grep {exists_path($_)} ("$w/failed-install", "$w/trees/failed-install");
        fail('failed installation identity changed') unless @saved == 1 && same(ident($saved[0]),
            $p->{candidate_id}) && !exists_path("$w/candidate")
            && !exists_path("$w/trees/candidate");
        fail('failed tree still active') if exists_path($dest) && same(ident($dest),
            $p->{candidate_id});
    } else {
        fail('unused candidate missing') unless -d "$w/candidate" && !-l "$w/candidate";
    }
    unlink("$dir/pending-install.json") or fail('cannot clear pending installation pointer');
    sync_dir($dir);
    return 1;
}

# Recover from a separate process using only durable evidence, not the
# previous process' Perl globals. The caller owns the global install lock.
sub install_recover_registered {
    my ($dir, $alias) = @_;
    my ($r, $p) = install_pending_plan($dir, $alias);
    return 'NO_PENDING' unless $r;
    $work = $r->{workspace};
    $root = $p->{destination};
    ($owner, $group) = @$p{qw(uid gid)};
    $fixture = 0;
    $home_fs = $p->{home_layout}//0;
    if ($p->{state} eq 'STAGED') {
        # No publication intent exists. The complete staged tree is retained.
        fail('staged candidate missing') unless -d "$work/candidate" && !-l "$work/candidate";
        install_checkpoint($p, 'FAILED_RETAINED');
    } elsif ($p->{state} eq 'ASSIGNING') {
        # A crash during chown/chmod may leave a partly assigned candidate.
        # No live rename or alias creation has been authorized yet.
        fail('unexpected destination or alias after assignment') if exists_path($root)
            || exists_path($alias);
        my @locations = grep {exists_path($_)} ("$work/candidate", "$work/failed-install",
            "$work/trees/candidate", "$work/trees/failed-install");
        fail('ambiguous assignment recovery') unless @locations == 1 && same(ident($locations[0]),
            $p->{candidate_id});
        my $src = $locations[0];
        my $failed = dirname($src).'/failed-install';
        require_no_unknown_writers({}, $src, $failed);
        if ($src ne $failed) {
            if ((lstat($work))[2]&0077) {
                install_home_data_check($work, $p);
                fail('unexpected exposed assignment path') unless $src eq "$work/trees/candidate";
                owner_file_call(sub {move_tree($src, $failed); 1});
            } else {
                # Root-private staging: the account cannot access these paths.
                move_tree($src, $failed);
            }
        }
        install_checkpoint($p, 'FAILED_RETAINED');
    } elsif ($p->{state} =~ /\ASERVICE_/) {
        install_recover_service($p);
    } elsif ($p->{state} =~ /\A(?:ACTIVATING|PUBLISHED|DATABASE|DATABASE_READY)\z/) {
        # No service publication intent. Never touch a pre-existing unit.
        for my $role (@start) {
            my $v = unit_info($role);
            fail('unit state ambiguous during installation recovery') unless $v->{ok}
                && ($v->{LoadState}//'') eq 'not-found' && unit_stopped($v);
        }
        install_retain_failed_publication($p);
    }
    install_pending_clear($dir, $alias);
    return $p->{state};
}

sub ui_open_log {
    return if $ui_log;
    my ($action) = @_;
    $action = 'update' unless defined($action) && $action =~  /\A(?:install|update|restore|backup)\z/;
    my $p = manager_state_directory(1);
    $ui_logpath = "$p/$action-".POSIX::strftime('%Y%m%d-%H%M%S',
        localtime).'-'.substr(random_token(),
        0, 12).'.log';
    sysopen($ui_log, $ui_logpath, O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW,
        0600) or fail("create log: $!");
    $ui_log->autoflush(1);
    print {$ui_log} "DXSpider Manager ", VERSION, " action=$action started=", time,
        " installation=",
        ui_safe($root), "\n";
    print "Technical log: $ui_logpath\n";
}

sub ui_step {
    my ($label, $cb) = @_;
    print "  $label ...\n" if $label =~ /Preparing|Checking remote|Calculating|Rechecking/;
    print {$ui_log} "\n=== $label ===\n";
    # Redirect actual file descriptors so subprocess output, including Git's
    # diagnostics, is captured as well. Preserve interactive console for events.
    open my $out, '>&', \*STDOUT or fail('save stdout');
    open my $err, '>&', \*STDERR or fail('save stderr');
    $out->autoflush(1);
    STDOUT->flush;
    STDERR->flush;
    open STDOUT, '>&', $ui_log or fail('redirect stdout');
    open STDERR, '>&', $ui_log or fail('redirect stderr');
    STDOUT->autoflush(1);
    STDERR->autoflush(1);
    $ui_console = $out;
    my ($result, $e);
    my $ok = eval{
        $result = $cb->();
        1
    };
    $e = $@;
    print {$ui_log} $e unless $ok;
    STDOUT->flush;
    STDERR->flush;
    open STDOUT, '>&', $out or die 'restore stdout';
    open STDERR, '>&', $err or die 'restore stderr';
    STDOUT->autoflush(1);
    STDERR->autoflush(1);
    undef $ui_console;
    ui_result($ok ? "[ OK ] $label" : "[FAIL] $label (see technical log)");
    return($ok, $result, $e);
}

sub ui_revision {
    if ($home_fs && !$fs_child) {
        my @args = @_;
        return owner_file_call(sub {ui_revision(@args)});
    }
    my ($r) = @_;
    my %v = (branch => 'unknown', head => 'unknown', describe => 'unavailable');
    return \%v unless -d "$r/.git" && !-l "$r/.git";
    my ($ok, $s) = capture_status(git($r, 'symbolic-ref', '-q', 'HEAD'));
    chomp $s;
    if (!$ok) { $v{branch} = 'detached'; }
    elsif ($s =~ m{\Arefs/heads/(.+)\z}) { $v{branch} = $1; }
    ($ok, $s) = capture_status(git($r, 'rev-parse', 'HEAD'));
    chomp $s;
    $v{head} = $s if $ok;
    ($ok, $s) = capture_status(git($r, 'describe', '--long'));
    chomp $s;
    $v{describe} = $s if $ok;
    return \%v;
}

sub ui_ports {
    my ($known) = @_;
    my $o = listener_owners($known);
    my %p;
    for my $l(tcp_listeners()) {
        next unless $o->{$l->{inode}} && loopback_candidate($l, $l->{port});
        $p{$l->{port}} = 1
    }
    return sort {$a<=>$b} keys %p
}

# ==========================================================================
# 17. Operator service and capacity presentation
# ==========================================================================

sub ui_services {
    my ($u, $inventory_blocks) = @_;
    ($u, $inventory_blocks) = service_inventory() unless $u;
    my $known = known_unit_processes($u);
    my @manual;
    my %unmanaged_web;
    my @other;
    my @custom;
    # Never infer a restart contract from cwd alone. Match candidate for display;
    # the engine's manual_contract will still verify it before any future action.
    for my $q(unknown_writers($known, $root)) {
        my $p = proc_info($q->[0]) or next;
        if (manual_tree_candidate($p, $root)) {
            push @manual, $p
        } elsif (my $role = unmanaged_web_role($p, $root)) {
            push @{$unmanaged_web{$role}}, $p;
        } else {
            my $name = optional_read("/proc/$q->[0]/comm");
            chomp $name;
            push @other, "PID $q->[0] ".ui_safe($name)." ($q->[1])"
        }
    }
    my %s;
    my @block = @$inventory_blocks;
    for my $r(@start) {
        my $v = $u->{$r};
        my $load = $v->{LoadState}//'unknown';
        my $active = $v->{ActiveState}//'unknown';
        my $label = $ui_label{$r};
        my $o = {state => 'Unknown', after => 'BLOCKED', unit => $v->{name}, ports => []};
        if ($unmanaged_web{$r}) {
            my @p = @{$unmanaged_web{$r}};
            if (@p == 1 && manual_companion_safe($v) && manual_web_launch_match($p[0],$r)) {
                $o->{state} = "Running manually (PID $p[0]{pid})";
                $o->{after} = 'Restart manually (requires confirmed launch contract)';
                $o->{manual} = 1;
                $o->{companion_state} = $active;
                $o->{manual_unit_guard} = {load => $load, sha => $v->{unit_sha}, identity => unit_identity($v)};
                $o->{process} = $p[0];
                $o->{ports} = [ui_ports({$p[0]{pid} => $p[0]{start}})];
            } else {
                my $pids = join(', ', map {$_->{pid}} @p);
                $o->{state} = "Unmanaged web process (PID $pids); systemd $active";
                push @block, "$label: unmanaged web process PID $pids; launch/stop contract not verified";
            }
        }
        elsif ($r eq 'spider' && @manual && $load eq 'loaded' && !$v->{associated}) {
            push @block, 'DXSpider manual process and unrelated companion unit; review before update';
        }
        elsif ($load eq 'loaded' && !$v->{associated}) {
            $o->{state} = 'Unit not associated with this installation';
            $o->{after} = 'SKIPPED (unrelated unit)';
        }
        elsif (!$v->{ok}) {
            $o->{state} = 'systemd status unavailable';
            push @block, "$label unit inventory unavailable"
        }
        elsif ($r eq 'spider' && @manual) {
            if (@manual == 1 && manual_companion_safe($v)) {
                $o->{state} = "Running manually (PID $manual[0]{pid})";
                $o->{after} = 'Restart manually (requires confirmed launch contract)';
                $o->{manual} = 1;
                $o->{companion_state} = $active;
                $o->{manual_unit_guard} = {load => $v->{LoadState}, sha => $v->{unit_sha},
                    identity => unit_identity($v)};
                $o->{process} = $manual[0];
                $o->{ports} = [ui_ports({$manual[0]{pid} => $manual[0]{start}})]
            } else {
                $o->{state} = 'Ambiguous manual/systemd processes or unsafe companion unit';
                push @block, 'DXSpider process identity or companion unit not verified'
            }
        }
        elsif ($load eq 'not-found') {
            $o->{state} = $r eq 'spider'?'Stopped / manual start pending':'Service not installed';
            $o->{after} = $r eq 'spider'?'Remain stopped; operator starts manually':'SKIPPED (no unit)'
        }
        elsif ($load eq 'loaded' && $active =~ /\A(?:inactive|failed)\z/ && unit_stopped($v)) {
            $o->{state} = 'Stopped (systemd)';
            $o->{after} = 'Remain stopped';
            $o->{inactive} = 1;
            $o->{unit_info} = $v;
        }
        elsif ($load eq 'loaded' && unit_definition_ok($v, $r) && $active eq 'active'
            && $v->{confirmed}) {
            my $problem = unit_stop_error($v, $r);
            if (length $problem) {
                $o->{state} = 'Unsafe service stop';
                push @block, "$label: $problem";
                $s{$r} = $o;
                next;
            }
            $o->{state} = $active eq 'active'?"Running (systemd, PID $v->{MainPID})":'Stopped (systemd)';
            $o->{after} = service_desired(1, $active eq 'active')
                ? 'Restart existing service' : 'Remain stopped';
            $o->{unit_info} = $v;
            $o->{inactive} = 1 if $active eq 'inactive';
            if ($v->{confirmed}) {
                $o->{ports} = [ui_ports(unit_members($v))];
            }
        }
        else {
            $o->{state} = "Unverified unit ($load/$active)";
            my $problem = unit_definition_error($v, $r);
            push @block, length($problem) ? "$label: $problem" : "$label unit state not verified"
        }
        $s{$r} = $o;
    }
    push @block, 'Other process references: '.join(', ',
        @other) if @other;
    return {roles => \%s, block => \@block, custom => \@custom};
}

sub ui_service_table {
    my ($s, $action) = @_;
    $action //= 'update';
    for my $r(@start) {
        print "\n" if $r ne $start[0];
        my $x = $s->{roles}{$r};
        my $state = $x->{state};
        $state =~ s/ \(PID \d+\)//;
        $state =~ s/\(systemd, PID \d+\)/(systemd)/;
        printf "  %-14s %s\n", $ui_label{$r}, $state;
        print "                 Unit: $x->{unit}\n" if $x->{unit_info} && $x->{unit};
        if ($x->{manual} && ($x->{manual_unit_guard}{load}//'') eq 'loaded') {
            print "                 Unit: $x->{unit} ($x->{companion_state}; left unchanged)\n";
        }
        print "                 After $action: $x->{after}\n"
    }
    print "\n";
    for my $b(@{$s->{block}}) {
        print {$ui_log} "SERVICE BLOCK: $b\n" if $ui_log;
        if ($b =~ /^Other process references:/) {
            print "\n  BLOCK: $b\n  Stop the indicated process or close its writable files before retrying.\n"
        } else {
            print "  BLOCK: $b\n"
        }
    }
    print {$ui_log} $json->encode($s), "\n" if $ui_log;
}

sub default_service_probe {
    my ($r, $port) = @_;
    return $r eq 'spider'
        ? {type => 'prompt', port => $port, expect => 'login: '}
        : {type => 'title', port => $port, path => '/', status => 200,
            expect => $r eq 'web'?'DXSpider Web':'DXSpider Web Supervision'};
}

sub select_service_probe {
    my ($r, $o) = @_;
    my %default = (spider => 7300, web => 7380, admin => 7381);
    my @ports = sort { ($b == $default{$r}) <=> ($a == $default{$r}) || $a <=> $b }
        grep { $r ne 'spider' || $_ != 27754 } @{$o->{ports}};
    for my $port (@ports) {
        my $p = default_service_probe($r, $port);
        local $manual_launch_dir = "$root/perl";
        my $ok = eval {
            $o->{manual} ? manual_contract($o->{process}, $p, $r) : probe_unit($r, $p, $o->{unit_info});
            1;
        };
        if ($ok) {
            print "  $ui_label{$r} port $port: verified\n";
            return $p;
        }
        my $err = $@;
        print "  $ui_label{$r} port $port: ", ui_safe($err), "\n";
        die $err unless readiness_retryable($err);
    }
    return undef;
}

sub ui_probe_preview {
    my ($s) = @_;
    my %probes;
    for my $r (@start) {
        my $o = $s->{roles}{$r};
        next if $o->{after} =~ /\A(?:Remain stopped|SKIPPED|BLOCKED)/;
        if ($o->{manual}) {
            return undef unless ui_yes("Restart the observed manual $ui_label{$r} with its verified account?", 1);
        }
        my $p = select_service_probe($r, $o);
        $probes{$r} = $p if $p;
    }
    return \%probes;
}

sub ui_probes_complete {
    my ($services, $probes) = @_;
    return 0 unless ref($probes) eq 'HASH' && !@{$services->{block}};
    for my $r (@start) {
        my $o = $services->{roles}{$r};
        next if $o->{after} =~ /\A(?:Remain stopped|SKIPPED)/;
        unless ($probes->{$r}) {
            ui_result("[FAIL] Functional probe required for $ui_label{$r} before preparation.");
            return 0;
        }
    }
    return 1;
}

sub ui_gib {
    sprintf('%.2f GiB', $_[0]/1073741824)
}

sub ui_capacity {
    my ($download) = @_;
    my ($need, $in, $detail) = capacity($download, 0, 1);
    my ($free, $free_n) = available_capacity();
    return {%$detail, need => $need, in => $in, free => $free, free_n => $free_n,
        fits => capacity_fits($free,$free_n,$need,$in)?1:0};
}

sub ui_capacity_table {
    my ($c) = @_;
    print {$ui_log} "CAPACITY ", $json->encode($c), "\n" if $ui_log;
    for my $pair(['Available', $c->{free}], ['Required (peak)', $c->{need}],
        ['Additional backup (included)', $c->{backup}], ['Remaining at peak',
        $c->{free}-$c->{need}]) {
        printf "  %-30s %s\n", $pair->[0].':', ui_gib($pair->[1])
    }
    print "  Inodes: dynamic allocation (Btrfs; no fixed inode pool)\n" unless defined($c->{free_n});
    if($c->{backup_deferred}) {
        print '  Uncompressed backup estimate: ',ui_gib($c->{backup_upper}),"\n";
        print "  Compressed size is not known yet. The preparation estimate uses a minimum ZIP allowance.\n  Exact capacity is checked after services stop; if insufficient, the original is restarted.\n";
    }
    print $c->{fits}?($c->{backup_deferred}?"  Capacity: OK for preparation (backup size pending)\n":"  Capacity: OK (space and inodes)\n"):"  Capacity: BLOCK - insufficient space or inodes.\n";
}

sub ui_tracked_changes {
    my ($dirty) = @_;
    return ($dirty) if $dirty =~ /\A(?:NO_GIT|UNREADABLE_GIT)\z/;
    return grep {$_ !~ /\A(?:\?\?|!!) /} split /\0/, $dirty;
}

sub ui_compare_history {
    if ($home_fs && !$fs_child) {
        my @args = @_;
        return owner_file_call(sub {ui_compare_history(@args)});
    }
    my ($candidate, $old, $new) = @_;
    return 'Same revision' if $old eq $new;
    return 'Revision relationship not verified' unless $old =~ /\A[0-9a-f]{40,64}\z/
        && $new =~ /\A[0-9a-f]{40,64}\z/;
    for my $repo($candidate, $root) {
        my ($old_ok) = capture_status(git($repo, 'cat-file', '-e', "$old^{commit}"));
        next unless $old_ok;
        my ($new_ok) = capture_status(git($repo, 'cat-file', '-e', "$new^{commit}"));
        next unless $new_ok;
        my ($forward) = capture_status(git($repo, 'merge-base', '--is-ancestor', $old, $new));
        return 'Forward update (installed commit is an ancestor)' if $forward;
        my ($backward) = capture_status(git($repo, 'merge-base', '--is-ancestor', $new, $old));
        return 'Older revision (target is an ancestor of installed commit)' if $backward;
        my ($common) = capture_status(git($repo, 'merge-base', $old, $new));
        return 'Diverged revisions (neither is an ancestor)' if $common;
    }
    return 'Different revision; direction not verified from available Git history';
}

# ==========================================================================
# 18. Operator transaction and recovery workflows
# ==========================================================================

sub ui_journal {
    my $w = transaction_layout($root, $owner)->{work};
    my $p = "$w/journal.json";
    return ($w, undef) unless exists_path($p);
    protected_ancestors($w) unless $fixture;
    fail('unsafe journal location') if -l $w || -l $p || !-f $p;
    my @s = stat($p);
    fail('untrusted journal') unless @s && $s[4] == $> && !($s[2]&0022) && $s[7]<1048576;
    my $v = $json->decode(read_file($p));
    fail('journal does not match installation') unless ref($v) eq 'HASH'
        && ($v->{root}//'') eq $root;
    return($w, $v);
}

# ============================================================================
# Restore points: use only completed, verified manager transactions.
# No repository download and no merge with the current user's data.
# ============================================================================
# An older backup has no original digest: the import establishes a digest now.

sub legacy_backup_point {
    my ($dir) = @_;
    path_check($dir);
    fail('backup overlaps active installation') if under($dir, $root) || under($root, $dir);
    fail('backup path must be canonical') unless (realpath($dir)//'') eq $dir;
    my $p = dirname($dir);
    while (1) {
        my @s = lstat($p);
        fail('untrusted legacy backup ancestor') unless @s && S_ISDIR($s[2]) && $s[4] == $>
            && !($s[2]&0022);
        last if $p eq '/';
        $p = dirname($p);
    }
    my @d = lstat($dir);
    fail('unsafe legacy backup directory') unless @d && S_ISDIR($d[2]) && ($d[4] == $>
        || $d[4] == $owner) && !($d[2]&0022);
    sysopen my $fh, "$dir/config.backup",
        O_RDONLY|O_NOFOLLOW or fail('missing legacy backup metadata');
    my @st = stat($fh);
    fail('unsafe legacy backup metadata') unless @st && S_ISREG($st[2]) && $st[3] == 1
        && $st[4] == $>
        && !($st[2]&0022) && $st[7]>0 && $st[7] <= 8192;
    my $raw = '';
    my $n = read($fh, $raw, 8193);
    close $fh;
    fail('invalid legacy backup metadata size') unless defined($n) && $n == $st[7];
    my %fields;
    for my $line (split /\n/, $raw) {
        my ($k, $v) = $line =~ /\A(owner|group|old_type|old_dxs_path|old_service_path)=([^\x00-\x1f\x7f]+)\z/;
        fail('invalid or duplicate legacy backup field') unless defined($k) && !exists($fields{$k});
        $fields{$k} = $v;
    }
    fail('incomplete legacy backup metadata') unless keys(%fields) == 5;
    fail('legacy backup belongs to a different installation')
        unless (realpath($fields{old_dxs_path})//'') eq $root;
    fail('invalid legacy startup method') unless $fields{old_type} =~ /\A(?:service|pid)\z/;
    fail('legacy service path is not the reference Bash path')
        unless $fields{old_service_path} eq '/etc/systemd/system/dxspider.service';
    my @pw = getpwnam($fields{owner});
    my @gr = getgrnam($fields{group});
    fail('legacy backup account does not match current installation') unless @pw && @gr
        && $pw[2] == $owner && $gr[2] == $group;
    my $path = "$dir/spider";
    fail('legacy backup tree is missing or unsafe') unless -d $path && !-l $path
        && (realpath($path)//'') eq $path;
    my $point = {workspace => $dir, path => $path, kind => 'legacy', updated => $st[9],
        legacy_meta_sha => sha256_hex($raw)};
    # Check structure before hashing the complete tree. Do not exclude any logs
    # from a historical Bash backup, which did not use the manager's exclusions.
    verify_restore_point($point);
    require_no_unknown_writers({}, $path);
    $point->{sha} = manifest($path, '.');
    return $point;
}

sub retained_points {
    my $layout = transaction_layout($root, $owner);
    my $parent = $layout->{anchor};
    my $stem = basename($layout->{work});
    opendir my $dh, $parent or fail("cannot list restore points: $!");
    my @names = grep { $_ eq $stem || /\A\Q$stem\E-archive-\d+-[0-9a-f]{12}\z/ } readdir $dh;
    closedir $dh;
    my @points;
    for my $name (sort @names) {
        my $dir = File::Spec->catdir($parent, $name);
        my @st = lstat($dir);
        next unless @st && S_ISDIR($st[2]) && $st[4] == $> && !($st[2]&0066);
        my @js = lstat("$dir/journal.json");
        next unless @js && S_ISREG($js[2]) && $js[4] == $> && !($js[2]&0077) && $js[7]<1048576;
        my $v = eval { $json->decode(read_file("$dir/journal.json")) };
        next unless ref($v) eq 'HASH' && ($v->{version}//0) == 1 && ($v->{root}//'') eq $root
            && ($v->{fixture}//-1) == ($fixture?1:0);
        next unless ($v->{state}//'') =~  /\A(?:COMMITTED|ROLLED_BACK)\z/;
        for my $kind (qw(old backup)) {
            next if $kind eq 'old' && ($v->{state} ne 'COMMITTED' || $v->{cleanup_policy});
            next unless ($v->{home_layout}//0) == ($layout->{home}?1:0);
            my $tw = $layout->{home}?"$dir/trees":$dir;
            my $path = $kind eq 'old'?"$tw/old":($v->{backup_path}//"$tw/backup/spider");
            if ($kind eq 'backup' && defined($v->{backup_path})) {
                my $base = eval { sysop_backup_base() };
                next unless defined($base) && $path =~ m{^\Q$base\E/spider-\d{8}-\d{6}-[0-9a-f]{12}/spider$};
            }
            my $sha = $kind eq 'old'?$v->{old_sha}:$v->{backup_sha};
            next unless defined($sha) && $sha =~  /\A[0-9a-f]{64}\z/ && -d $path && !-l $path
                && (realpath($path)//'') eq $path;
            next if $kind eq 'old' && !same(ident($path), $v->{old_id});
            push @points, {workspace => $dir, path => $path, kind => $kind, sha => $sha,
                external => ($kind eq 'backup' && defined($v->{backup_path}))?1:0,
                updated => ($kind eq 'backup' ? ($v->{backup_created}//$v->{updated}//0) : ($v->{updated}//0))};
        }
    }
    unless ($fixture) {
        my %known = map {$_->{path}=>1} @points;
        my @external = eval {autonomous_backup_points()};
        print STDERR "Autonomous backup discovery: $@" if $@;
        push @points, grep {!$known{$_->{path}}++} @external;
    }
    return sort { $b->{updated}<=>$a->{updated} || $a->{path} cmp $b->{path} } @points;
}

sub verify_restore_point {
    my ($point) = @_;
    if ($point->{kind} eq 'zip') {
        zip_verify_point($point,undef,1); return $point->{sha};
    }
    if (!$fs_child && ($home_fs || ($owner && $point->{external}))) {
        require_no_unknown_writers({}, $point->{path}) if $point->{kind} eq 'legacy' || $point->{kind} eq 'orphan';
        return owner_file_call(sub {verify_restore_point($point)},1);
    }
    my $path = $point->{path};
    no_mounts($path);
    fail('restore point is not a real tree') unless -d $path && !-l $path
        && (realpath($path)//'') eq $path;
    for my $part (@persistent) {
        fail("restore point missing/unsafe $part") unless -d "$path/$part" && !-l "$path/$part";
    }
    fail('restore point has no safe DXVars.pm') unless -f "$path/local/DXVars.pm"
        && !-l "$path/local/DXVars.pm";
    fail('restore point has no real cluster.pl') unless -f "$path/perl/cluster.pl"
        && !-l "$path/perl"
        && !-l "$path/perl/cluster.pl";
    my @s = stat("$path/perl/cluster.pl");
    fail('restore point belongs to a different account') unless ($s[4] == $owner && $s[5] == $group)
        || ($point->{kind} eq 'old' && ($s[4] == $owner || $s[4] == 0));
    if ($point->{kind} eq 'backup' || $point->{kind} eq 'orphan') {
        for my $d (@backup_empty) {
            next unless exists_path("$path/$d");
            fail('unsafe excluded backup directory') unless -d "$path/$d" && !-l "$path/$d";
            opendir my $dh, "$path/$d" or fail('cannot read excluded backup directory');
            my @n = grep {$_ ne '.' && $_ ne '..'} readdir $dh;
            closedir $dh;
            fail('unexpected contents in excluded backup directory') if @n;
        }
        fail('backup manifest mismatch') unless defined($point->{sha}) && manifest($path, ':backup', '.') eq $point->{sha};
    } elsif ($point->{kind} eq 'legacy') {
        require_no_unknown_writers({}, $path) unless $fs_child;
        fail('legacy backup changed since import verification') if defined($point->{sha})
            && manifest($path, '.') ne $point->{sha};
    } else {
        fail('retained original manifest mismatch') unless manifest($path, '.') eq $point->{sha};
    }
    return manifest($path, '.');
}

sub restore_candidate_check {
    if ($home_fs && !$fs_child) {
        my @args = @_;
        return owner_file_call(sub {restore_candidate_check(@args)});
    }
    my $path = "$work/candidate";
    fail('restore candidate identity changed') unless same(ident($path), $j->{new_id});
    fail('restore candidate manifest changed') unless manifest($path, '.') eq
        ($j->{restore_candidate_sha}//$j->{restore_sha});
    fail('restore revision changed') unless git_value($path, 'rev-parse', 'HEAD') eq $j->{head}
        && git_value($path, 'symbolic-ref', 'HEAD') eq "refs/heads/$j->{branch}";
    fail('restore version metadata changed')
        unless version_metadata_equal(version_identity($path), $j->{git_version_metadata});
}

sub restore_prepare {
    my ($point, $normalize_restore) = @_;
    return restore_prepare_zip($point,$normalize_restore) if $point->{kind} eq 'zip';
    # Caller holds the stable installation lock. Re-discover and revalidate;
    # do not trust a path from an interactive selection or CLI argument alone.
    if ($point->{kind} eq 'orphan') {
        my $checked=orphan_backup_point($point->{path},1);
        fail('imported backup changed since verification') unless $checked->{sha} eq $point->{sha};
        $point=$checked;
    } elsif ($point->{kind} eq 'legacy') {
        my $checked = legacy_backup_point($point->{workspace});
        fail('legacy backup changed since selection') unless $checked->{sha} eq $point->{sha}
            && $checked->{legacy_meta_sha} eq $point->{legacy_meta_sha};
        $point = $checked;
    } else {
        my @match = grep {$_->{path} eq $point->{path}
            && $_->{sha} eq $point->{sha}} retained_points();
        fail('restore point disappeared or changed') unless @match == 1;
        $point = $match[0];
    }
    tools_check();
    no_mounts($root);
    if ($normalize_restore) {
        normalization_preflight($root, 0);
        normalization_preflight($point->{path}, 0);
    } else {
        owner_tree_preflight($root);
        owner_tree_preflight($point->{path});
    }
    my $sha = verify_restore_point($point);
    my $size = inventory_sizes($point->{path}, 1, 1, '.');
    my ($mb, $mn) = capacity_margin($size->{bytes}+$size->{sqlite_bytes},
        $size->{inodes}+$size->{sqlite_inodes});
    capacity_check($size->{bytes}+$size->{sqlite_bytes}+$mb,
        $size->{inodes}+$size->{sqlite_inodes}+$mn,
        1);
    my $archived = rollover_workspace();
    if (defined($archived) && $point->{workspace} eq $work) {
        $point->{path} = $archived.substr($point->{path}, length($work)) if under($point->{path},$work);
        $point->{workspace} = $archived;
    }
    fail('restore source changed during archival') unless verify_restore_point($point) eq $sha;
    configure_tmp();
    my $target = ui_revision($point->{path});
    fail('restore branch not supported') unless valid_branch($target->{branch});
    fail('restore HEAD unavailable') unless $target->{head} =~ /\A[0-9a-f]{40,64}\z/;
    $branch = $target->{branch};
    $backup = 0; # current tree is temporary rollback protection
    $j = {version => 1, operation => 'restore', root => $root, fixture => $fixture?1:0,
        systemd_fixture => $systemd_fixture?1:0, branch => $branch,
        head => $target->{head}, old_id => ident($root), backup => 0, reserve => $reserve,
        source_policy => 'retain-original',
        owner => $owner, group => $group, restore_source => $point->{path}, restore_sha => $sha,
            git_version_metadata => version_identity($point->{path})};
    $j->{home_layout} = 1 if $home_fs;
    $j->{cleanup_policy} = 1 unless $fixture;
    checkpoint('PLANNED');
    my $tw = tree_work();
    if ($normalize_restore) {
        $j->{normalize_restore} = 1;
        $j->{restore_candidate_sha} = copy_normalized_restore($point->{path}, "$tw/candidate", $sha);
    } else {
        owner_file_call(sub {run('cp', '-a', '--preserve=all', '--', $point->{path}, "$tw/candidate");
            return 1;});
    }
    $j->{new_id} = ident("$tw/candidate");
    restore_candidate_check();
    fail('restore source changed during copy') unless verify_restore_point($point) eq $sha;
    dxvars_restore_candidate("$tw/candidate");
    sqlite_check("$tw/candidate");
    restore_candidate_check();
    sync_tree("$tw/candidate");
    checkpoint('STAGED');
    print "RESTORE STAGED $j->{head}; original restore point retained\n";
}

sub restore_prepare_zip {
    my ($point,$normalize_restore)=@_;
    tools_check(); zip_require(); no_mounts($root); normalization_preflight($root,0);
    my $checked=zip_verify_point($point,zip_capacity_limits(),1);
    my $size=$checked->{size}; my ($mb,$mn)=capacity_margin($size->{bytes},$size->{inodes});
    capacity_check($size->{bytes}+$mb,$size->{inodes}+$mn,1);
    my $v=$checked->{manifest}{revision};
    fail('ZIP backup has no restorable Git revision') unless valid_branch($v->{branch}) && $v->{head}=~/\A[0-9a-f]{40,64}\z/;
    rollover_workspace(); configure_tmp();
    $branch=$v->{branch}; $backup=0;
    $j={version=>1,operation=>'restore',root=>$root,fixture=>$fixture?1:0,systemd_fixture=>$systemd_fixture?1:0,
        branch=>$branch,head=>$v->{head},old_id=>ident($root),backup=>0,reserve=>$reserve,source_policy=>'retain-original',
        owner=>$owner,group=>$group,restore_source=>$point->{path},restore_zip_sha=>$point->{sha},normalize_restore=>1};
    $j->{home_layout}=1 if $home_fs; $j->{cleanup_policy}=1 unless $fixture;
    checkpoint('PLANNED');
    my $candidate=tree_work().'/candidate';
    $j->{restore_candidate_sha}=zip_extract_point($point,$candidate,$checked);
    $j->{restore_sha}=$j->{restore_candidate_sha};
    $j->{new_id}=ident($candidate); $j->{git_version_metadata}=version_identity($candidate);
    restore_candidate_check(); dxvars_restore_candidate($candidate); sqlite_check($candidate); restore_candidate_check(); sync_tree($candidate);
    checkpoint('STAGED'); print "RESTORE STAGED $j->{head}; ZIP retained\n";
}

sub backup_transaction {
    my ($services,$probes,$published)=@_;
    fail('backup requires live confirmation') unless LIVE_ENABLED;
    acquire(1);
    if (replacement_boundary($root) && exists_path("$work/journal.json")) {
        load_journal();
        fail('mounted installation has a non-backup transaction; manual review required')
            unless ($j->{operation}//'') eq 'backup';
    }
    rollover_workspace(); configure_tmp();

    root_backup_tools_check();root_backup_inventory($root,0);
    my $v=zip_revision($root); $branch=valid_branch($v->{branch})?$v->{branch}:'mojo';
    my $base=sysop_backup_base(1); my $name=backup_zip_name($v);
    root_backup_destination($base);
    $j={version=>1,operation=>'backup',root=>$root,fixture=>$fixture?1:0,systemd_fixture=>$systemd_fixture?1:0,
        branch=>$branch,head=>$v->{head},old_id=>ident($root),new_id=>ident($root),backup=>0,reserve=>$reserve,
        owner=>$owner,group=>$group,backup_path=>"$base/$name",backup_format=>'zip-pax-v1',root_backup=>1};
    $j->{home_layout}=1 if $home_fs; checkpoint('PLANNED');
    my $ok=eval {
        local $SIG{INT}=sub {fail('interrupted')};local $SIG{TERM}=sub {fail('terminated')};
        local $approved_services=$services; local $approved_probes=$probes;
        local $manual_launch_dir="$root/perl";
        my $ctx=root_backup_prepare($base,$name);
        $j->{services}=service_plan();save_manual_environments();checkpoint('STOPPING');
        for my $r (@stop) {
            next unless $j->{services}{$r}{initial};
            $j->{intent}="stop:$r";checkpoint('STOPPING');ui_event("Stopping $r");adapter_stop($r);
            $j->{intent}="stopped:$r";checkpoint('STOPPING');ui_event("[ OK ] $r stopped");
        }
        quiescent();
        fail('active installation changed before backup') unless same(ident($root),$j->{old_id});
        root_backup_inventory($root,1);checkpoint('QUIESCENT');
        checkpoint('BACKING_UP');ui_event('Measuring, creating and verifying compressed backup');
        my $z=root_backup_zip($ctx);
        @{$j}{qw(backup_sha backup_meta_sha backup_created backup_bytes)}=@{$z}{qw(sha meta_sha created bytes)};
        checkpoint('BACKING_UP');
        $$published = { %$z } if $published;
        ui_event('[ OK ] ZIP verified and published');
        quiescent();
        fail('active installation changed during backup') unless same(ident($root),$j->{old_id});
        checkpoint('STARTING');ui_event('Restoring original service state');restore_policy('initial');
        checkpoint('VERIFIED');checkpoint('COMMITTED');1;
    };
    if(!$ok) {
        my $e=$@;print STDERR $e;
        root_backup_cleanup_warn() if $j->{state} eq 'PLANNED';
        if($j->{state}!~/\A(?:PLANNED|COMMITTED)\z/) {
            my $r=eval {recover_tx();1};
            if(!$r){print STDERR "RECOVERY REQUIRED: $@";eval{checkpoint('RECOVERY_REQUIRED')};}
        }
        die $e;
    }
    return $j->{backup_path};
}
sub ui_backup {
    my (undef,$existing)=ui_journal();
    fail('previous transaction requires recovery through Restore') if $existing
        && (($existing->{state}//'') !~ /\A(?:PLANNED|STAGED|COMMITTED|ROLLED_BACK)\z/
            || ($existing->{reconciliation}{status}//'') eq 'REVIEW_REQUIRED');
    ui_section('BACKUP SETTINGS');
    # BACKUP does not install or update DXSpider. Check actual requirements before stopping services.
    print "  Checking backup requirements only; no runtime package installation.\n";
    my ($ok,$details)=ui_step('Checking backup access and tools',sub {
        root_backup_tools_check();my $b=root_backup_inventory($root,0);
        my $base=sysop_backup_base(1);my $dir=root_backup_destination($base);
        my ($free,$in)=available_capacity(root_backup_fd_path($dir));
        return {base=>$base,estimate=>$b->{bytes},free=>$free,version=>zip_revision($root)};
    });return 1 unless $ok;
    print '  Installation: ',ui_safe($root),"\n  Version/build: ",ui_safe($details->{version}{describe}),
        "\n  Backup directory: ",ui_safe($details->{base}),"\n  Uncompressed estimate: ",ui_gib($details->{estimate}),
        "\n  Available: ",ui_gib($details->{free}),"\n";
    print "  BACKUP runs as root; ZIP is private (root-owned, 0600).\n  Existing source and destination permissions are not changed.\n  ZIP is streamed directly; exact compressed capacity is checked after services stop.\n  Historical log contents are excluded; original installation is not replaced.\n";
    print "  Filesystem lost+found is excluded from the ZIP and is not modified.\n" if mounted_lost_found($root);
    my ($sok,$services)=ui_step('Detecting running services',sub {ui_services()});return 1 unless $sok;
    ui_service_table($services, 'backup');return 1 if @{$services->{block}};
    if (!LIVE_ENABLED) { $ui_outcome='preview'; return 0; }
    my $probes=ui_probe_preview($services);return 1 unless ui_probes_complete($services,$probes);
    return 0 unless ui_yes('Create compressed backup now? Running services will be interrupted',0);
    ui_section('CREATING BACKUP');
    my $published;
    my ($done,$path,$error)=ui_step('Backup and service recovery',sub {backup_transaction($services,$probes,\$published)});
    close $lock if $lock;undef $lock;
    ui_section('BACKUP RESULT',0);
    if($done){$ui_outcome='success';ui_result('[ OK ] Backup created successfully.');print "  Backup: ",ui_safe($path),"\n  Size: ",ui_gib($j->{backup_bytes}),"\n  Original service state restored.\n";return 0;}
    if ($published) {
        ui_result('[ OK ] Backup ZIP created and verified.');
        print "  Backup: ",ui_safe($published->{path}),"\n  Size: ",ui_gib($published->{bytes}),"\n";
        ui_result('[FAIL] Post-backup operation reported an error.');
        if (($j->{state}//'') eq 'ROLLED_BACK') {
            ui_result('[ OK ] Original service state restored by recovery.');
        } else {
            ui_result('[FAIL] Service recovery not confirmed; review technical log.');
        }
    } else {
        ui_result('[FAIL] Backup operation did not complete.');
    }
    print '  Reason: ',ui_safe($error),"\n";
    print '  Transaction state: ',ui_safe($j->{state}//'unknown'),"\n" if $j;return 1;
}

sub ui_reconciliation {
    my ($previous) = @_;
    ui_section('ROLLED BACK TRANSACTION - DATA REVIEW');
    print "  The previous installation has been restored.\n";
    print "  The failed candidate contains persistent changes.\n";
    print "  No data will be merged or deleted.\n";
    return 0 unless LIVE_ENABLED;
    my ($ok, $report) = ui_step('Checking retained failed tree and differences', sub {
        acquire(0);
        load_journal();
        fail('transaction changed since selection') unless $j->{state} eq 'ROLLED_BACK'
            && ($j->{sequence}//0) == ($previous->{sequence}//0)
            && same($j->{old_id}, $previous->{old_id}) && same($j->{new_id}, $previous->{new_id});
        return reconciliation_report();
    });
    my $archived;
    if ($ok) {
        print "\n  Differences compared with the CURRENT installation (not the historical baseline):\n";
        for my $d (@{$report->{directories}}) {
            printf "  %-15s %s\n", $d->{dir}, $d->{complete}?"$d->{count} differences":'comparison incomplete';
            print '    ', ui_safe($_), "\n" for @{$d->{sample}};
            print "    ... see full log\n" if $d->{count} > @{$d->{sample}};
        }
        print "  Detailed comparison: $ui_logpath\n";
        print "  Failed tree: ", ui_safe(tree_work().'/failed'), "\n";
        print "  Original persistence digest: ", ui_safe($j->{reconciliation}{baseline_sha}), "\n";
        print "  Failed persistence digest: ", ui_safe($report->{digest}), "\n";
        if (ui_yes('Acknowledge review and archive failed transaction without merging?', 0)) {
            ($ok, $archived) = ui_step('Recording review and archiving transaction', sub {
                reconciliation_acknowledge($report->{digest});
                return archive_tx();
            });
            print "  Retained transaction: ", ui_safe($archived), "\n" if $ok;
        }
    }
    close $lock if $lock;
    undef $lock;
    return $archived ? 1 : 0;
}

sub ui_restore {
    my ($w, $previous) = ui_journal();
    my $backup_recovery_only = replacement_boundary($root);
    require_interrupted_backup($previous,$root) if $backup_recovery_only;

    if ($previous && ($previous->{reconciliation}{status}//'') eq 'REVIEW_REQUIRED'
        && $previous->{state} eq 'ROLLED_BACK') {
        return 1 unless ui_reconciliation($previous);
        ($w, $previous) = ui_journal();
    }
    if ($previous && ($previous->{state}//'') !~ /\A(?:PLANNED|STAGED|COMMITTED|ROLLED_BACK)\z/) {
        ui_section(($previous->{operation}//'') eq 'backup'?'INTERRUPTED BACKUP':'INTERRUPTED UPDATE OR RESTORE');
        print '  Transaction: ', ui_safe($previous->{state}), "\n  Workspace: ", ui_safe($w), "\n";
        if (!LIVE_ENABLED) {
            print "  Production recovery is unavailable in preview mode. No changes made.\n";
            return 1;
        }
        return 0 unless ui_yes(($previous->{operation}//'') eq 'backup'?'Recover the original service state?':'Recover the previous installation and service state?', 0);
        my ($ok) = ui_step('Recovering interrupted transaction', sub {
            acquire(0);
            load_journal();
            require_interrupted_backup($j,$root) if $backup_recovery_only;
            fail('transaction changed since selection')
                unless ($j->{sequence}//0) == ($previous->{sequence}//0) && same($j->{old_id},
                $previous->{old_id}) && same($j->{new_id}, $previous->{new_id});
            my $recovered=eval {recover_tx();1};
            unless ($recovered) {my $e=$@; checkpoint('RECOVERY_REQUIRED'); die $e;}
            fail('rollback not verified') unless $j->{state} eq 'ROLLED_BACK';
        });
        close $lock if $lock;
        undef $lock;
        $ui_outcome='success' if $ok;
        return $ok?0:1;
    }
    if ($previous && $previous->{state} eq 'COMMITTED' && $previous->{cleanup_policy}
        && ($previous->{cleanup_status}//'') ne 'DONE' && LIVE_ENABLED) {
        ui_section('COMMITTED TRANSACTION - CLEANUP PENDING');
        print "  The active installation was committed. Temporary previous-tree cleanup is pending.\n";
        if (ui_yes('Retry previous-tree cleanup now?', 1)) {
            my ($ok) = ui_step('Completing committed cleanup', sub {
                acquire(0); load_journal();
                fail('transaction changed since selection') unless $j->{state} eq 'COMMITTED'
                    && ($j->{sequence}//0) == ($previous->{sequence}//0)
                    && same($j->{new_id},$previous->{new_id});
                fail('cleanup still pending') unless cleanup_committed_old();
            });
            close $lock if $lock; undef $lock;
            return 1 unless $ok;
        }
    }
    ui_section('AVAILABLE RESTORE POINTS');
    my @points = retained_points();
    my $legacy = '/home/spider.backup';
    if (exists_path("$legacy/config.backup")) {
        my $p = eval { legacy_backup_point($legacy) };
        if ($p) { push @points, $p; }
        else { print {$ui_log} "Legacy backup not offered: $@" if $ui_log; }
    }
    print "  No previous installation or backup found.\n" unless @points;
    if (@points) {
        printf "  %-4s  %-16s  %-21s  %-7s  %s\n", 'No.','Date / Time','Type','Branch','Version/build';
        print "  ----  ----------------  ---------------------  -------  -------------------\n";
    }
    for my $i (0..$#points) {
        my $p = $points[$i];
        my $v = $p->{kind} eq 'zip' ? $p->{display} : eval { ui_revision($p->{path}) };
        print {$ui_log} "Restore point version: $@\n" if $@ && $ui_log;
        $v ||= {};
        $p->{display} = $v;
        printf "  %-4s  %-16s  %-21s  %-7s  %s\n", '['.($i+1).']', POSIX::strftime('%Y-%m-%d %H:%M',localtime($p->{updated})),
            $p->{kind} eq 'old'?'Previous installation':$p->{kind} eq 'legacy'?'Bash backup':$p->{kind} eq 'orphan'?'Unverified directory':$p->{kind} eq 'zip'?'ZIP backup':'Additional backup',
            ui_safe($v->{branch}//'unknown'),ui_safe($v->{describe}//'unavailable');
    }
    print "\n  [Z] Select a Manager ZIP backup file\n  [B] Select a Bash backup directory\n  [Q] Cancel\n\n";
    my $choice = ui_ask('Select restore point (Q to cancel)', undef);
    return 0 if !defined($choice) || $choice =~ /\Aq\z/i;
    my $p;
    if ($choice =~ /\Az\z/i) {
        return 1 unless update_dependencies(1);
        my $file=ui_ask('Absolute ZIP backup path',undef); return 0 unless defined $file;
        my ($ok,$point)=ui_step('Reading ZIP manifest',sub {zip_read_point($file)}); return 1 unless $ok; $p=$point;
    } elsif ($choice =~ /\Ab\z/i) {
        my $dir = ui_ask('Backup directory', '/home/spider.backup');
        return 0 unless defined $dir;
        my ($ok, $point) = ui_step('Checking Bash backup', sub {legacy_backup_point($dir)});
        return 1 unless $ok;
        $p = $point;
        $p->{display} = ui_revision($p->{path});
    } else {
        fail('invalid restore point') unless $choice =~ /\A[1-9][0-9]*\z/ && $choice <= @points;
        $p = $points[$choice-1];
    }
    if ($p->{kind} eq 'orphan') {
        print "  WARNING: no original journal; integrity baseline can only be established now.\n";
        return 0 unless ui_yes('Import this trusted directory backup?',0);
        my ($ok,$point)=ui_step('Checking imported directory backup',sub {orphan_backup_point($p->{path},1)}); return 1 unless $ok;
        $p=$point; $p->{display}=ui_revision($p->{path});
    }
    if ($p->{kind} eq 'zip') {
        return 1 unless update_dependencies(1);
        print "  ZIP integrity is not a signature. Restore only backups you trust.\n";
        return 0 unless ui_yes('Use this trusted ZIP backup?',0);
    }
    ui_section('RESTORE PLAN');
    my ($ok, $size) = ui_step('Checking restore point and space', sub {
        my $s;
        if ($p->{kind} eq 'zip') { $s=zip_verify_point($p,zip_capacity_limits(),1)->{size}; }
        else { verify_restore_point($p); $s=inventory_sizes($p->{path},1,1,'.'); }
        my ($mb, $mn) = capacity_margin($s->{bytes}+$s->{sqlite_bytes},
            $s->{inodes}+$s->{sqlite_inodes});
        capacity_check($s->{bytes}+$s->{sqlite_bytes}+$mb, $s->{inodes}+$s->{sqlite_inodes}+$mn, 1);
        return $s;
    });
    return 1 unless $ok;
    print '  Installation: ', ui_safe($root), "\n";
    print '  Current: ', ui_safe(ui_revision($root)->{describe}), "\n";
    print '  Restore: ', ui_safe($p->{display}{describe}//'unavailable'), "\n";
    print '  Restore data: ', ui_gib($size->{bytes}), "\n";
    print '  Restore source: ', ui_safe($p->{path}), "\n";
    print "  Imported backup: integrity baseline established now, not at backup creation.\n  Historical service files will not be installed; current startup policy applies.\n" if $p->{kind} eq 'legacy' || $p->{kind} eq 'orphan';
    print "\n  Historical configuration and user data will replace current data.\n  The current tree is temporary rollback protection and will be deleted after success.\n  The selected restore point will be retained.\n";
    my $normalize_restore = 1;
    print "  The restore copy will be normalized to the installation account.\n";
    if (!LIVE_ENABLED) {
        print "\n  Production restoration is not enabled. Only preparation is available.\n";
        return 0 unless ui_yes('Prepare and verify the restore candidate?', 0);
    }
    my ($services, $probes);
    if (LIVE_ENABLED) {
        ui_section('RESTORE SERVICE PLAN');
        my ($sok, $detected) = ui_step('Detecting services', sub {ui_services()});
        return 1 unless $sok;
        $services = $detected;
        ui_service_table($services);
        $probes = ui_probe_preview($services);
        return 1 unless ui_probes_complete($services, $probes);
    }
    my ($prepared) = ui_step('Preparing restore candidate', sub {
        acquire(1);
        restore_prepare($p, $normalize_restore);
        return 1;
    });
    close $lock if $lock;
    undef $lock;
    return 1 unless $prepared;
    ui_result('[ OK ] Restore candidate verified. Active installation unchanged.');
    if (LIVE_ENABLED) {
        return ui_execute_staged($services, $probes, {%$j});
    }
    $ui_outcome='preview';
    return 0;
}

# Final authorization and transaction execution; do not stop services until
# the operator confirms the verified plan in a live interactive session.

sub ui_execute_staged {
    my ($services, $probes, $expected, $before) = @_;
    fail('production activation disabled') unless LIVE_ENABLED;
    fail('service preflight blocked') if @{$services->{block}};
    for my $r (@start) {
        my $o = $services->{roles}{$r};
        next if $o->{after} =~ /\A(?:Remain stopped|SKIPPED)/;
        fail("functional probe required for $ui_label{$r}") unless $probes->{$r};
    }
    print "\n  The manager will stop and restart the appropriate services.\n  The current installation is retained until successful commit, then removed.\n";
    print "  No additional backup: the current tree will not be a restore point after success.\n" unless $expected->{backup};
    if (($expected->{operation}//'update') eq 'update') {
        my ($ok, $d) = ui_step('Reviewing current local program changes', sub {installed_git_changes($root)});
        if ($ok) {
            my @changes = ui_tracked_changes($d);
            if (@changes) {
                print "  WARNING: current program changes are not in the new checkout; save them separately if needed.\n";
                print '  ', ui_safe($_), "\n" for @changes;
            }
        }
    }
    return 0 unless ui_yes('Perform the operation now? Services will be interrupted', 0);
    ui_section('EXECUTING TRANSACTION');
    my ($ok, $status, $error) = ui_step('Running verified transaction', sub {
        acquire(0);
        load_journal();
        fail('prepared transaction changed') unless $j->{state} eq 'STAGED' && same($j->{new_id},
            $expected->{new_id}) && same($j->{old_id}, $expected->{old_id})
            && $j->{head} eq $expected->{head};
        $manual_launch_dir = $services->{roles}{spider}{manual}?"$root/perl":'';
        ($spider_port, $web_port,
            $admin_port) = map { $probes->{$_}{port}//0 } qw(spider web admin);
        $probe_config = '';
        local $approved_services = $services;
        local $approved_probes = $probes;
        my $status = execute_transaction();
        fail('transaction failed; inspect journal and recovery result') if $status;
        return 0;
    });
    close $lock if $lock;
    undef $lock;
    ui_section('OPERATION RESULT',0);
    if ($ok && !$status && $j->{state} eq 'COMMITTED') {
        $ui_outcome='success';
        ui_result('[ OK ] Operation completed successfully.');
        my $v = ui_revision($root);
        if ($before) { ui_version_matrix(['Previous','Installed'],[$before,$v]); }
        print '  Installation: ', ui_safe($root), "\n  Branch: ", ui_safe($v->{branch}),
            "\n  Version/build: ", ui_safe($v->{describe}), "\n";
        my $tw = tree_work();
        print (($j->{cleanup_status}//'') eq 'DONE' ? "  Temporary previous installation: removed\n" : "  Previous installation retained: $tw/old (cleanup pending)\n");
        print "  Additional backup: ", ($j->{backup_path}//"$tw/backup/spider"), "\n" if $j->{backup};
        return 0;
    }
    ui_result('[FAIL] Operation did not complete.');
    my $reason = $transaction_error || $error || 'Unknown transaction failure';
    $reason =~ s/\s+\z//;
    print '  Reason: ', ui_safe($reason), "\n";
    print '  Transaction state: ', ui_safe($j->{state}//'unknown'), "\n  Retained workspace: ",
        ui_safe($work), "\n" if $j;
    return 1;
}

sub update_dependencies {
    my ($need_zip,$need_ssh)=@_;
    my $tools_ok = eval { tools_check(); zip_require() if $need_zip; 1 };
    my $runtime_ok = eval { runtime_modules($need_ssh) };
    return 1 if $tools_ok && $runtime_ok;
    print "  Required tools, runtime modules or DXSSH dependencies are missing or incompatible.\n";
    if (!LIVE_ENABLED) { print "  Preview cannot install host packages.\n"; return 0; }
    return 0 unless ui_yes('Install missing dependencies before proceeding?', 1);
    my (undef, $actions) = install_distro(optional_read('/etc/os-release'));
    my $state = manager_state_directory(1);
    my $scratch = "$state/dependencies-".substr(random_token(),0,24);
    mkdir($scratch,0700) or fail('create dependency workspace');
    install_dependencies($actions, $scratch,$need_zip?1:0,$need_ssh,$need_ssh?[as_owner()]:[]);
    tools_check(); zip_require() if $need_zip;
    fail('required runtime modules or DXSSH dependencies still missing under installation account')
        unless runtime_modules($need_ssh);
    return 1;
}

# Advisory remote comparison, never changes installed Git or the transaction.
# Use the same annotated-tag policy as staging; do not infer builds from hashes.
sub ui_remote_versions {
    my ($installed, @branches) = @_;
    @branches = qw(mojo test) unless @branches;
    fail('invalid preview branch') if grep {!valid_branch($_)} @branches;
    my %seen;
    @branches = grep {!$seen{$_}++} @branches;
    return owner_file_call(sub {ui_remote_versions($installed, @branches)},1) if !$fs_child && $owner;
    my ($url) = source_urls();
    my %rows = map {$_ => {branch=>$_, head=>'unknown', describe=>'unavailable', status=>'UNAVAILABLE'}} @branches;
    my @refs;
    for my $br (@branches) {
        my $head = remote_head($url,$br);
        next unless $head;
        $rows{$br}{head}=$head;
        push @refs, "refs/heads/$br:refs/remotes/origin/$br";
    }
    return \%rows unless @refs;
    # Capacity estimate is the same conservative estimate used for staging.
    # The scratch checkout is removed before staging; it is not a backup.
    my ($scratch, $scratch_id);
    my $ok = eval {
        my $g = inventory_sizes($root,0,0,nonpersistent_parts($root));
        my $bytes=max_of(32*1048576,2*$g->{bytes});
        my $inodes=max_of(256,2*$g->{inodes});
        my ($mb,$mn)=capacity_margin($bytes,$inodes);
        capacity_check($bytes+$mb,$inodes+$mn,0);
        my $parent=dirname($root);
        fail('remote preview parent is not writable') unless -w $parent;
        require File::Temp;
        $scratch=File::Temp::tempdir('.dxs-version-preview-XXXXXXXX',DIR=>$parent,CLEANUP=>0);
        $scratch_id=ident($scratch) // fail('remote preview scratch missing');
        local $ENV{TMPDIR}=$scratch;
        local $ENV{TMP}=$scratch;
        local $ENV{TEMP}=$scratch;
        my $repo="$scratch/repo";
        run('timeout','60',as_owner('git','init','--quiet',$repo));
        run(git($repo,'remote','add','origin',$url));
        run('timeout','600',as_owner('git','-c','core.hooksPath=/dev/null','-C',$repo,'fetch','--no-tags','--',$url,@refs));
        for my $br (@branches) {
            my $row=$rows{$br};
            next if $row->{head} eq 'unknown';
            my $valid=eval {
                fail('remote changed during preview') unless git_value($repo,'rev-parse',"refs/remotes/origin/$br") eq $row->{head};
                run(git($repo,'checkout','--quiet','--detach',"refs/remotes/origin/$br"));
                my $meta=import_version_tags($repo,$url,1);
                $row->{describe}=$meta->{describe} if $meta;
                $row->{status}=ui_version_status($repo,$installed,$row);
                1;
            };
            print "REMOTE VERSION $br: $@" unless $valid;
        }
        1;
    };
    my $err=$@;
    if (defined $scratch) {
        # Scratch was created exclusively by this worker under the validated
        # parent; no path from the remote repository is used as the rm target.
        my $clean = eval {
            fail('invalid remote preview scratch') unless dirname($scratch) eq dirname($root)
                && basename($scratch) =~ /\A\.dxs-version-preview-[A-Za-z0-9_]+\z/;
            fail('remote preview scratch identity changed') unless $scratch_id && same(ident($scratch),$scratch_id);
            no_mounts($scratch);
            run('rm', '-rf', '--one-file-system', '--', $scratch);
            fail('remote preview scratch remains') if exists_path($scratch);
            1;
        };
        print "REMOTE PREVIEW CLEANUP PENDING $scratch: $@" unless $clean;
    }
    print "REMOTE VERSION PREVIEW: $err" unless $ok;
    return \%rows;
}

sub ui_version_status {
    my ($repo,$old,$new)=@_;
    return 'UNAVAILABLE' unless ($new->{head}//'') =~ /\A[0-9a-f]{40,64}\z/;
    return 'UNKNOWN' unless ($old->{head}//'') =~ /\A[0-9a-f]{40,64}\z/;
    my $change=($old->{branch}//'') ne ($new->{branch}//'');
    return $change?'BRANCH CHANGE':'UP TO DATE' if $old->{head} eq $new->{head};
    my $history=ui_compare_history($repo,$old->{head},$new->{head});
    return 'UPDATE' if $history =~ /^Forward update/;
    return 'DOWNGRADE' if $history =~ /^Older revision/;
    return 'DIVERGED' if $history =~ /^Diverged revisions/;
    return 'UNKNOWN';
}

sub ui_version_matrix {
    my ($labels,$rows)=@_;
    my @fields=map {
        my ($version,$build)=($_->{describe}//'') =~ /\A(\d+(?:\.\d+)*)-(\d+)-g[0-9a-f]+\z/;
        [$version//'unavailable',$build//'unavailable',$_->{branch}//'unknown',
            ($_->{head}//'') =~ /\A[0-9a-f]{40,64}\z/ ? substr($_->{head},0,12):'unknown',$_->{status}//'-'];
    } @$rows;
    my @names=qw(Version Build Branch Commit Status);
    my @widths=map {my $i=$_; my $w=length($labels->[$i]); for my $v (@{$fields[$i]}) {$w=length($v) if length($v)>$w;} max_of(14,$w)} 0..$#$labels;
    my $line=sub {my ($name,@v)=@_; printf '  %-10s',$name; for my $i (0..$#v) {printf '  %-*s',$widths[$i],ui_safe($v[$i]);} print "\n";};
    print "\n";
    $line->('',@$labels);
    $line->('----------',map {'-' x $_} @widths);
    for my $i (0..$#names) {$line->($names[$i],map {$_->[$i]} @fields);}
    print "\n";
}

sub ui_select_update_branch {
    my ($v) = @_;
    my $default = valid_branch($v->{branch}) ? $v->{branch} : 'mojo';
    while (1) {
        my $b = ui_ask('Target branch (mojo, test or other existing branch)', $default);
        return undef unless defined $b;
        unless (valid_branch($b)) {
            print "Invalid branch name. Use letters, digits, _, -, ., + or / in a valid Git branch name.\n";
            next;
        }
        return $b if standard_branch($b);
        my ($ok,$rows) = ui_step("Checking remote branch $b", sub {
            my $r = ui_remote_versions($v, $b);
            fail('branch not found or primary remote unavailable')
                unless ($r->{$b}{head}//'') =~ /\A[0-9a-f]{40,64}\z/;
            return $r;
        });
        unless ($ok) {
            print "  Branch '$b' could not be verified at the primary remote. Try again.\n";
            next;
        }
        ui_version_matrix(['Installed', 'Remote '.$b], [$v,$rows->{$b}]);
        print "  Selected branch: $b\n";
        print "  Some remote version metadata is unavailable (see technical log).\n"
            if ($rows->{$b}{describe}//'unavailable') eq 'unavailable';
        return $b;
    }
}

sub ui_update_plan {
    my ($v) = @_;
    my (undef, $existing) = ui_journal();
    if ($existing && ($existing->{reconciliation}{status}//'') eq 'REVIEW_REQUIRED'
        && $existing->{state} eq 'ROLLED_BACK') {
        return 1 unless ui_reconciliation($existing);
        (undef, $existing) = ui_journal();
    }
    fail('previous transaction requires recovery through Restore') if $existing
        && (($existing->{state}//'') !~ /\A(?:PLANNED|STAGED|COMMITTED|ROLLED_BACK)\z/
            || ($existing->{reconciliation}{status}//'') eq 'REVIEW_REQUIRED');
    ui_section('UPDATE SETTINGS');
    my ($remote_ok,$remote_versions)=ui_step('Checking remote branch versions',sub {ui_remote_versions($v)});
    $remote_versions ||= {map {$_=>{branch=>$_,status=>'UNAVAILABLE'}} qw(mojo test)};
    ui_version_matrix(['Installed','Remote mojo','Remote test'],[$v,$remote_versions->{mojo},$remote_versions->{test}]);
    print "  Remote source: ",ui_safe((source_urls())[0]),"\n  Remote values are advisory; the downloaded candidate is verified separately.\n";
    print "  Some remote version metadata is unavailable (see technical log).\n"
        if grep {($_->{describe}//'unavailable') eq 'unavailable'} values %$remote_versions;
    my $selected = ui_select_update_branch($v);
    return 0 unless defined $selected;
    $branch = $selected;
    $normalize_update = 1;
    return 1 unless update_dependencies(0,1);
    my ($ok, $audit) = ui_step('Checking access and tools', sub {
        tools_check(); no_mounts($root);
        for my $d (@persistent) { fail("missing/unsafe $d") unless -d "$root/$d" && !-l "$root/$d"; }
        return normalization_preflight($root, 0);
    });
    return 1 unless $ok;
    print "  Candidate ownership and permissions will always be normalized.\n";
    print "  Original installation remains unchanged until activation; personal HOME files are preserved.\n";
    {
        $backup = ui_yes('Create an additional backup?', 1);
        return 0 unless defined $backup;
        if ($backup) {
            my $dir = eval { sysop_backup_base() };
            if (!$dir) {
                my $err=$@; $err =~ s/\s+\z//;
                ui_result('[WARNING] '.ui_safe($err));
                return 0 unless ui_yes('Continue without additional backup?',0);
                $backup=0;
            } else {
                return 1 unless update_dependencies(1);
                my ($bok) = ui_step('Checking additional backup access', sub {backup_preflight($root,0,0)});
                return 1 unless $bok;
                print '  Backup directory: ', ui_safe($dir), " (ZIP)\n";
            }
        }
    }
    my ($cok, $c) = ui_step('Checking available space', sub {ui_capacity(1)});
    return 1 unless $cok;
    ui_capacity_table($c);
    return 1 unless $c->{fits};
    my ($sok, $services) = ui_step('Detecting running services', sub {ui_services()});
    return 1 unless $sok;
    ui_service_table($services);
    return 1 if @{$services->{block}};
    my $probes = ui_probe_preview($services);
    return 1 unless ui_probes_complete($services, $probes);
    my ($dok, $dirty) = ui_step('Reading local changes (information only)', sub {installed_git_changes($root)});
    return 1 unless $dok;
    my @tracked = ui_tracked_changes($dirty);
    if (@tracked) {
        print "  WARNING: local program changes or unavailable Git metadata.\n";
        print "  Program files will come from the new repository; original tree removed after success.\n";
        print {$ui_log} 'LOCAL CHANGES ', $json->encode(\@tracked), "\n" if $ui_log;
    }
    $allow_dirty = 1; # explicit confirmation below includes this policy
    print "  Preserve local, local_data, local_cmd, filter, connect, scripts.\n";
    print "  Replace program files, data/ and .git from a new checkout.\n";
    return 0 unless ui_yes('Prepare new installation (no downtime)?', 1);
    my ($staged) = ui_step('Downloading fresh Git candidate', sub {
        local @ENV{qw(TMPDIR TEMP TMP)};
        fail('root required for staging') unless $> == 0;
        # Terminal journals from a different group must be archived with their
        # original recorded identity BEFORE creating a new owner workspace.
        my (undef, $previous) = ui_journal();
        archive_terminal_foreign_identity($previous);
        acquire(1); rollover_workspace(); prepare(); return 1;
    });
    close $lock if $lock; undef $lock;
    return 1 unless $staged && $j && $j->{state} eq 'STAGED';
    ui_section('CANDIDATE READY');
    my $target={branch=>$j->{branch},head=>$j->{head},describe=>$j->{git_version_metadata}{describe}};
    $target->{status}=ui_version_status(tree_work().'/candidate',$v,$target);
    ui_version_matrix(['Installed','Target'],[$v,$target]);
    print '  Source: ', ui_safe($j->{remote}), "\n";
    if ($j->{dxvars_plan}) {
        my $m=$j->{dxvars_plan};
        print "\n  DXVars.pm reconstruction: ",$m->{preserved}," existing assignments preserved; ",scalar(@{$m->{added}})," new defaults to include.\n";
        print "  Missing: ",join(', ',@{$m->{added}}),"\n" if @{$m->{added}};
    }
    if (!LIVE_ENABLED) {
        $ui_outcome='preview';
        print "  Preview complete. Candidate retained; no services stopped.\n";
        return 0;
    }
    return ui_execute_staged($services, $probes, {%$j},$v);
}

# ==========================================================================
# 19. Clean installation planning and staging
# ==========================================================================

# ============================================================================
# Clean-install planning and verified staging.
# Host changes are permitted only after explicit live interactive approval.
# ============================================================================

sub install_distro_map {
    # Exact distro_actions(2).conf received on 2026-11-22.
    my $table=<<'DISTROS';
CentOS Linux 8,install_epel_8 ; install_package_CentOS_8
Rocky Linux 8,install_epel_8 ; install_package_CentOS_8
Rocky Linux 9,install_epel_9 ; install_package_Rocky_9
AlmaLinux 9,install_epel_9 ; install_package_Rocky_9
Raspbian GNU/Linux 9,install_package_debian
Raspbian GNU/Linux 10,install_package_debian
Raspbian GNU/Linux 11,install_package_debian
Raspbian GNU/Linux 12,install_package_debian
Raspbian GNU/Linux 13,install_package_debian
Debian GNU/Linux 9,install_package_debian
Debian GNU/Linux 10,install_package_debian
Debian GNU/Linux 11,install_package_debian
Debian GNU/Linux 12,install_package_debian
Debian GNU/Linux 13,install_package_debian
Ubuntu 22,install_package_debian
Ubuntu 24,install_package_debian
Ubuntu 25,install_package_debian
Ubuntu 26,install_package_debian
Fedora Linux 39,install_package_Rocky_9
Fedora Linux 40,install_package_Rocky_9
Fedora Linux 41,install_package_Rocky_9
Linux Mint 21,install_package_debian
zorin,install_package_debian
DISTROS
    return {map { split /,/, $_, 2 } split /\n/, $table};
}

sub install_distro {
    my ($text) = @_;
    my ($id) = $text =~ /^ID="?([a-z0-9_-]+)"?$/m;
    my ($major) = $text =~ /^VERSION_ID="?(\d+)(?:\.[^"\n]*)?"?$/m;
    my %names = (ubuntu => 'Ubuntu', linuxmint => 'Linux Mint', debian => 'Debian GNU/Linux',
        raspbian => 'Raspbian GNU/Linux', fedora => 'Fedora Linux', centos => 'CentOS Linux',
        rocky => 'Rocky Linux', almalinux => 'AlmaLinux');
    my $key = ($id//'') eq 'zorin'?'zorin':defined($major)
        && exists($names{$id//''})?"$names{$id} $major":'';
    my $map = install_distro_map();
    fail('distribution is not listed in the supplied installer configuration')
        unless exists $map->{$key};
    return ($key, [split /\s*;\s*/, $map->{$key}]);
}

sub install_dependency_commands {
    my ($actions) = @_;
    my @rpm=qw(
        git curl gzip unzip coreutils procps-ng rsync tar util-linux perl perl-TimeDate
        perl-Time-HiRes perl-Curses perl-Net-Telnet perl-Data-Dumper perl-DB_File
        perl-ExtUtils-MakeMaker perl-Digest-MD5 perl-Digest-SHA perl-IO-Compress
        perl-Net-CIDR-Lite perl-App-cpanminus perl-JSON perl-JSON-XS perl-Mojolicious
        perl-Data-Structure-Util perl-Math-Round perl-EV perl-DBI perl-DBD-SQLite perl-DBD-MySQL
        perl-DBD-MariaDB
    );
    my @deb=qw(
        perl git rsync curl iproute2 gzip unzip procps tar coreutils util-linux libio-compress-perl
        cpanminus libssl-dev zlib1g-dev libtimedate-perl libnet-telnet-perl libcurses-perl
        libdigest-sha-perl libdata-dumper-simple-perl libjson-perl libmojolicious-perl
        libdata-structure-util-perl libmath-round-perl libev-perl libjson-xs-perl
        libnet-cidr-lite-perl libdbi-perl libdbd-sqlite3-perl libhtml-parser-perl
        libio-socket-inet6-perl libarchive-zip-perl libmailtools-perl libwww-perl libio-pty-perl
        libauthen-sasl-perl libnet-smtp-ssl-perl libemail-sender-perl
    );
    my @cmd;
    for my $a (@$actions) {
        if ($a eq 'install_epel_8' || $a eq 'install_epel_9') {
            push @cmd, ['dnf', '-y', 'makecache', '--refresh'], ['dnf', '-y', 'install',
                'epel-release'];
        } elsif ($a eq 'install_package_CentOS_8' || $a eq 'install_package_Rocky_9') {
            push @cmd, ['dnf', '-y', 'makecache', '--refresh'], ['dnf', '-y', 'install', @rpm];
        } elsif ($a eq 'install_package_debian') {
            push @cmd, ['apt-get', 'update', '-y'], ['apt-get', 'install', '-y', @deb];
        } else { fail('unrecognized distribution action'); }
    }
    return \@cmd;
}

sub install_account_name {
    my ($s) = @_;
    # Restrict the planned Unix identifiers to portable simple names.
    fail('invalid account/group name') unless defined($s) && $s =~ /\A[a-z_][a-z0-9_-]{0,30}\z/;
    return $s;
}

sub install_path_anchor {
    my ($dest) = @_;
    path_check($dest);
    fail('reserved installation location') if $dest eq '/' || $dest eq '/home' || $dest eq '/root'
        || under($dest, '/tmp') || under($dest, '/var/tmp') || under($dest, '/proc')
        || under($dest, '/sys') || under($dest, '/dev') || under($dest, '/etc')
        || under($dest, '/var/log') || under($dest, '/var/lib/dxs-manager');
    fail('installation destination already exists; nothing will be overwritten')
        if exists_path($dest);
    my $parent = dirname($dest);
    while (!exists_path($parent)) {
        $parent = dirname($parent);
    }
    fail('installation parent is a symlink or noncanonical') unless -d $parent
        && (realpath($parent)//'') eq $parent;
    my $dev = (stat($parent))[0];
    my $p = $parent;
    while (1) {
        my @s = lstat($p);
        fail('unsafe installation ancestor') unless @s && S_ISDIR($s[2]);
        if ($s[4] == 0 && !($s[2]&0022) && $s[0] == $dev) {
            my $q = $p;
            my $trusted = 1;
            while (1) {
                my @a = lstat($q);
                if (!@a || !S_ISDIR($a[2]) || $a[4] != 0 || ($a[2]&0022)) {
                    $trusted = 0;
                    last;
                }
                last if $q eq '/';
                $q = dirname($q);
            }
            return $p if $trusted;
        }
        last if $p eq '/';
        $p = dirname($p);
    }
    fail('no trusted staging directory on target filesystem');
}

sub install_callsign {
    my ($s) = @_;
    $s = uc($s//'');
    # Same pattern as DXUtil::is_callsign in the supplied revision.
    fail('invalid callsign') if $s =~ /^Q\w+$/i || $s =~ /^R[A\d]+N+D[O\d]+M+$/i
        || $s !~ m!\A(?:\d?[A-Z]{1,2}\d{0,2}/)?(?:\d?[A-Z]{1,2}\d{1,5})[A-Z]{1,8}(?:-\d{1,2})?(?:/[0-9A-Z]{1,7})?(?:/(?:AM?|MM?|P))?\z!;
    return $s;
}

sub install_locator_center {
    my ($q) = @_;
    $q = uc($q//'');
    fail('six-character Maidenhead locator required') unless $q =~ /\A[A-R]{2}[0-9]{2}[A-X]{2}\z/;
    my ($p1, $p2, $p3, $p4, $p5, $p6) = unpack 'AAAAAA', $q;
    # DXBearing::qratoll in the exact candidate supplied by the operator.
    my $lon = (ord($p1)-65)*20+$p3*2+(ord($p5)-65+0.5)/12-180;
    my $lat = (ord($p2)-65)*10+$p4+(ord($p6)-65+0.5)/24-90;
    return ($q, $lat, $lon);
}

sub install_perl_literal {
    my ($value, $optional) = @_;
    fail('empty or invalid configuration value') unless defined($value) && ($optional || $value =~ /\S/)
        && $value !~ /[\x00-\x1f\x7f]/;
    $value =~ s/([\\'])/\\$1/g;
    return "'$value'";
}

sub install_configure_candidate {
    my ($tree, $cfg) = @_;
    for my $d (@persistent, 'cmd_import') {
        mkdir("$tree/$d", 0700) or fail("create $d: $!") unless exists_path("$tree/$d");
        fail("unsafe installation directory $d") unless -d "$tree/$d" && !-l "$tree/$d";
    }
    for my $d ('local_data') {
        opendir my $dh, "$tree/$d" or fail('cannot inspect fresh data directory');
        my @n = grep {$_ ne '.' && $_ ne '..' && $_ ne '.gitignore'
            && $_ ne '.cvsignore'} readdir $dh;
        closedir $dh;
        fail('fresh clone unexpectedly contains runtime data') if @n;
    }
    my $node = install_callsign($cfg->{node});
    my $sysop = install_callsign($cfg->{sysop});
    fail('node and SYSOP callsigns must differ') if $node eq $sysop;
    my ($q, $lat, $lon) = ('', undef, undef);
    ($q, $lat, $lon) = install_locator_center($cfg->{locator}) if length($cfg->{locator}//'');
    my %v = (mycall => install_perl_literal($node), myalias => install_perl_literal($sysop),
        myname => install_perl_literal($cfg->{name}),
        myemail => install_perl_literal($cfg->{email}, 1),
        mylocator => install_perl_literal($q, 1), myqth => install_perl_literal($cfg->{qth}, 1),
        mylatitude => defined($lat)?sprintf('%.8f', $lat):'undef',
        mylongitude => defined($lon)?sprintf('%.8f', $lon):'undef');
    my $file = "$tree/perl/DXVars.pm.issue";
    fail('missing DXVars template') unless -f $file && !-l $file;
    my $s = read_file($file);
    for my $k (sort keys %v) {
        my $n = ($s =~ s/^(\s*(?:our\s+)?\$\Q$k\E\s*=\s*)[^\n;]*(;[^\n]*)$/$1$v{$k}$2/mg);
        fail("DXVars template field $k is not unique") unless $n == 1;
    }
    fail('unexpected SQLite DSN template; review required')
        unless $s =~ /^\s*our\s+\$userdsn\s*=\s*"dbi:SQLite:dbname=\$root\/local_data\/dxusers\.db"\s*;/m;
    write_file("$tree/local/DXVars.pm", $s);
    my $port = $cfg->{port};
    fail('invalid listener port') unless defined($port) && $port =~ /\A[0-9]+\z/ && $port >= 1
        && $port <= 65535;
    fail('Telnet port conflicts with DXSpider internal port 27754') if $port == 27754;
    my $lf = "$tree/perl/Listeners.pm";
    fail('missing listener template') unless -f $lf && !-l $lf;
    my $l = read_file($lf);
    my $count = ($l =~ s/^([ \t]*)#[ \t]*(\["0\.0\.0\.0",\s*)7300(\],.*)$/$1$2$port$3/mg);
    fail('IPv4 listener template is not unique') unless $count == 1;
    write_file("$tree/local/Listeners.pm", $l);
    return 1;
}

sub install_prepare_candidate {
    my ($cfg) = @_;
    fail('root required for installation preparation') unless $> == 0;
    tools_check();
    my $anchor = install_path_anchor($cfg->{destination});
    $root = File::Spec->catdir($anchor, '.dxs-install-capacity-check');
    $home_fs = 0; $home_anchor = undef;
    $owner = $>;
    $group = (stat($anchor))[5];
    $fixture = 0;
    # A remote repository size is not known before the clone; use a minimum
    # safety floor, not a claimed exact estimate. Check real size afterwards.
    my ($mb, $mn) = capacity_margin(0, 0);
    capacity_check($mb, $mn, 1);
    $work = File::Spec->catdir($anchor, '.dxs-install-'.time.'-'.substr(random_token(), 0, 12));
    mkdir($work, 0700) or fail('create private install staging directory');
    sync_dir($anchor);
    configure_tmp();
    $branch = $cfg->{branch};
    $j = {operation => 'install-preparation', branch => $branch};
    stage_git(sub { capacity_check($mb, $mn, 1) });
    my $candidate = "$work/candidate";
    install_configure_candidate($candidate, $cfg);
    my $size = inventory_sizes($candidate, 1, 0, '.');
    my $sha = manifest($candidate, '.');
    sync_tree($candidate);
    write_file("$work/install-plan.json", $json->encode({version => 1,
        operation => 'install-preparation', destination => $cfg->{destination},
        user => $cfg->{user},
        group => $cfg->{group}, branch => $branch, head => $j->{head}, remote => $j->{remote},
        version_metadata => $j->{git_version_metadata}, port => $cfg->{port},
        startup => $cfg->{startup}, candidate_sha => $sha, state => 'STAGED',
        bytes => $size->{bytes},
        inodes => $size->{inodes}, created => time})."\n");
    sync_dir($work);
    $root = $cfg->{destination};
    print "INSTALL PREPARATION STAGED $work\n";
    return {path => $work, bytes => $size->{bytes},
        describe => $j->{git_version_metadata}{describe}//'unavailable', head => $j->{head}};
}

# ==========================================================================
# 19b. Clean installation execution primitives
# ==========================================================================
# The physical destination must remain compatible with acquire() afterwards.
# Do not change ownership of a user's home merely to satisfy that restriction.

sub install_managed_parent {
    my ($dest, $home) = @_;
    install_path_anchor($dest);
    fail('home-managed parent requires privilege separation; choose a protected physical directory')
        if defined($home) && under($dest, $home) && !-d $home;
    my $parent = dirname($dest);
    my $p = $parent;
    while (!exists_path($p)) { $p = dirname($p); }
    while (1) {
        my @s = lstat($p);
        fail("installation parent is not root-managed: $p") unless @s && S_ISDIR($s[2])
            && $s[4] == 0
            && !($s[2]&0022);
        last if $p eq '/';
        $p = dirname($p);
    }
    return $parent;
}

sub install_make_managed_parent {
    my ($dest, $home) = @_;
    my $parent = install_managed_parent($dest, $home);
    my @missing;
    my $p = $parent;
    while (!exists_path($p)) {
        unshift @missing, $p;
        $p = dirname($p);
    }
    for my $dir (@missing) {
        mkdir($dir, 0755) or fail("create installation parent $dir: $!");
        chmod(0755, $dir) or fail("mode installation parent $dir");
        sync_dir(dirname($dir));
    }
    return install_managed_parent($dest, $home);
}

# Validate the chosen physical path without modifying an existing HOME.
# A missing home for a new account is allowed only under a protected ancestor;
# the actual account's home and identity are rechecked after useradd.

sub install_parent_plan {
    my ($dest, $home, $uid) = @_;
    my $anchor = install_path_anchor($dest);
    fail('installation cannot replace the account HOME') if defined($home) && $dest eq $home;
    my $p = dirname($dest);
    $p = dirname($p) until exists_path($p);
    my $layout = transaction_layout(File::Spec->catfile($p, '.dxs-layout-probe'), $uid);
    fail('unknown account owns destination ancestry') if $layout->{home} && !defined($uid);
    if (!defined($uid) && defined($home) && under($dest, $home)) {
        fail('new account HOME already exists') if exists_path($home);
    }
    return $layout;
}

sub install_account_parent {
    my ($dest, $account) = @_;
    my $layout = install_parent_plan($dest, $account->{home}, $account->{uid});
    my @missing;
    my $p = dirname($dest);
    while (!exists_path($p)) {
        unshift @missing, $p;
        $p = dirname($p);
    }
    my $make = sub {
        for my $dir (@missing) {
            mkdir($dir, 0750) or fail("create installation parent $dir: $!");
            chmod(0750, $dir) or fail("mode installation parent $dir");
            sync_dir(dirname($dir));
        }
        return 1;
    };
    if ($layout->{home}) {
        my @saved = ($home_fs, $owner, $group, $work);
        ($home_fs, $owner, $group, $work) = (1, $account->{uid}, $account->{gid}, undef);
        my $ok = eval {owner_file_call($make); 1}; my $err = $@;
        ($home_fs, $owner, $group, $work) = @saved;
        die $err unless $ok;
    } else {
        # Preserve the existing protected-parent implementation and traversal.
        install_make_managed_parent($dest, $account->{home});
    }
    return transaction_layout($dest, $account->{uid});
}

sub install_home_data_check {
    my ($w, $plan) = @_;
    fail('home publication plan not bound to account') unless $plan->{home_layout}
        && ($plan->{uid}//0)>0 && ($plan->{gid}//0)>0;
    my @st = lstat("$w/trees");
    fail('unsafe home install data workspace') unless @st && S_ISDIR($st[2])
        && $st[4] == $plan->{uid}
        && $st[5] == $plan->{gid} && !($st[2]&0077) && $st[0] == (stat($w))[0];
    return 1;
}

# Pure plan; executable commands are argument lists, never shell strings.
sub install_account_commands {
    my ($cfg, $pw, $gr, $member) = @_;
    my $u = install_account_name($cfg->{user});
    my $g = install_account_name($cfg->{group});
    fail('root is not a clean-install SYSOP account') if $u eq 'root' || ($pw && $pw->[2] == 0);
    fail('root is not a clean-install group') if $g eq 'root' || ($gr && $gr->[2] == 0);
    my @cmd;
    push @cmd, ['groupadd', $g] unless $gr;
    push @cmd, ['useradd', '-m', '-s', '/bin/bash', '-g', $g, $u] unless $pw;
    push @cmd, ['usermod', '-aG', $g, $u] if $pw && !$member;
    return \@cmd;
}

sub install_create_accounts {
    my ($cfg) = @_;
    my @pw = getpwnam($cfg->{user});
    my @gr = getgrnam($cfg->{group});
    my $member = @pw && @gr && ($pw[3] == $gr[2] || grep {$_ eq $cfg->{user}} split /\s+/,
        $gr[3]//'');
    my $commands = install_account_commands($cfg, @pw?\@pw:undef, @gr?\@gr:undef, $member);
    run(@$_) for @$commands;
    @pw = getpwnam($cfg->{user}); @gr = getgrnam($cfg->{group});
    fail('account creation or group assignment failed') unless @pw && @gr && $pw[2]>0 && $gr[2]>0
        && ($pw[3] == $gr[2] || grep {$_ eq $cfg->{user}} split /\s+/, $gr[3]//'');
    return {uid => $pw[2], gid => $gr[2], home => $pw[7],
        new_account => scalar(grep {$_->[0] eq 'useradd'} @$commands)?1:0};
}

# Keep the SSH installation separate from the core package list: some of the
# older distributions do not package a sufficiently recent FFI::Platypus.
# A missing native Perl package must not prevent the documented CPAN fallback.
sub install_dxssh_dependencies {
    my ($actions, @prefix) = @_;
    return 1 if dxssh_runtime_check(@prefix);
    fail('DXSSH dependencies are mandatory; install libssh >= 0.10.6 and FFI::Platypus >= 2.00 manually')
        unless defined($actions) && @$actions;
    my (@refresh, @install, @query, $lib, $ffi, @build);
    if (grep {$_ eq 'install_package_debian'} @$actions) {
        @refresh = ('apt-get', 'update', '-y');
        @install = ('apt-get', 'install', '-y');
        $lib = 'libssh-4'; $ffi = 'libffi-platypus-perl';
        @query = ('apt-cache', 'show', $ffi);
        @build = qw(build-essential pkg-config libffi-dev cpanminus);
    } elsif (grep {$_ eq 'install_package_CentOS_8' || $_ eq 'install_package_Rocky_9'} @$actions) {
        @refresh = ('dnf', '-y', 'makecache', '--refresh');
        @install = ('dnf', '-y', 'install');
        $lib = 'libssh'; $ffi = 'perl-FFI-Platypus';
        @query = ('dnf', '-q', 'list', '--available', $ffi);
        @build = qw(gcc make perl-devel pkgconf-pkg-config libffi-devel perl-App-cpanminus);
    } else {
        fail('automatic DXSSH package installation is not configured for this distribution');
    }
    fail("missing package manager $install[0]") unless find_tool($install[0]);
    ui_event('Installing required DXSSH dependencies');
    run(@refresh);
    run(@install, $lib);
    if (!dxssh_ffi_ready(@prefix)) {
        # Prefer a native package when available. Do not mask actual package
        # installation failures (e.g. broken dpkg or a failed RPM transaction).
        fail("missing package query tool $query[0]") unless find_tool($query[0]);
        my ($available, $metadata) = capture_status(@query);
        my $status = $?;
        fail(command_failure_text($status, @query))
            if $status == -1 || ($status & 127) || ($status >> 8) >= 128;
        if ($available && $metadata =~ /\S/) {
            run(@install, $ffi);
        } else {
            print "DXSSH: native package $ffi not available; using CPAN fallback\n";
        }
        if (!dxssh_ffi_ready(@prefix)) {
            ui_event('Installing FFI::Platypus via CPAN (minimum version 2.00)');
            run(@install, @build);
            my $cpanm = find_tool('cpanm') or fail('missing cpanminus for DXSSH');
            run($^X, $cpanm, 'FFI::Platypus');
        }
    }
    fail('DXSSH dependencies still incompatible: libssh >= 0.10.6 and FFI::Platypus >= 2.00 required; use supported distribution packages')
        unless dxssh_runtime_check(@prefix);
    return 1;
}

sub install_dependencies {
    my ($actions, $scratch,$need_zip,$need_ssh,$ssh_prefix) = @_;
    $ssh_prefix ||= [];
    $need_zip=1 unless defined $need_zip;
    fail('dependency workspace must be private') unless -d $scratch && !-l $scratch
        && (stat($scratch))[4] == 0 && !((stat($scratch))[2]&0077);
    local $ENV{TMPDIR} = $scratch;
    local $ENV{TEMP} = $scratch;
    local $ENV{TMP} = $scratch;
    local $ENV{PERL_CPANM_HOME} = "$scratch/cpanm";
    local $ENV{DEBIAN_FRONTEND} = 'noninteractive';
    my $ready = eval {
        tools_check(); zip_require() if $need_zip;
        my @missing = missing_runtime_modules([]);
        fail('missing runtime modules: '.join(',', @missing)) if @missing;
        1;
    };
    if ($ready) {
        print "Existing core dependencies verified; no core package installation needed\n";
        install_dxssh_dependencies($actions, @$ssh_prefix) if $need_ssh;
        return 1;
    }
    my $why = $@;
    print "Dependencies need attention: $why";
    fail('automatic package installation is not configured for this distribution; install the missing dependencies and retry')
        unless defined($actions) && @$actions;
    my $commands = install_dependency_commands($actions);
    for my $cmd (@$commands) {
        fail("missing package manager $cmd->[0]") unless find_tool($cmd->[0]);
        ui_event('Installing required system packages');
        run(@$cmd);
    }
    my @missing = missing_runtime_modules([]);
    if (@missing) {
        my $cpanm = find_tool('cpanm') or fail('missing cpanminus after native packages');
        for my $module (@missing) {
            ui_event("Installing missing Perl module $module");
            run($^X, $cpanm, $module);
        }
    }
    @missing = missing_runtime_modules([]);
    fail('DXSpider Perl modules still missing: '.join(',', @missing)) if @missing;
    tools_check(); zip_require() if $need_zip;
    install_dxssh_dependencies($actions, @$ssh_prefix) if $need_ssh;
    return 1;
}

# Preserve tracked executable bits. The reference installer uses group-writable
# data and setgid directories; never chmod through a symlink or an external hardlink.

sub install_assign_tree {
    my ($tree, $uid, $gid) = @_;
    fail('non-root SYSOP and group required') unless $uid>0 && $gid>0;
    no_mounts($tree);
    manifest($tree, '.'); # rejects special files and external hardlinks
    run('chown', '-hR', '--no-dereference', "$uid:$gid", '--', $tree);
    walk($tree, sub {
        my ($path, $st) = @_;
        fail('ownership assignment failed') unless $st->[4] == $uid && $st->[5] == $gid;
        return if S_ISLNK($st->[2]);
        my $rel = substr($path, length($tree));
        return if $rel =~ m{^/\.git(?:/|$)};
        my $fresh = $rel !~ m{^/(?:local|local_data|local_cmd|filter|connect|scripts)(?:/|$)};
        my $mode = candidate_mode($st->[2], $fresh);
        return if $mode == ($st->[2]&07777);
        my ($ok, $listing) = capture_status('ls', '-ldn', '--color=never', '--', $path);
        fail("cannot inspect installation ACL: $path") unless $ok;
        return if $listing =~ /\A.[rwxstST-]{9}\+/;
        fail("unknown installation access method: $path")
            unless $listing =~ /\A.[rwxstST-]{9}(?: |\. )/;
        chmod($mode, $path) or fail("mode $path: $!");
    }, (stat($tree))[0]);
    sync_tree($tree);
}

sub install_service_text {
    my ($cfg, $physical) = @_;
    my $u = install_account_name($cfg->{user});
    my $g = install_account_name($cfg->{group});
    path_check($physical);
    fail('unsafe systemd path') unless $physical=~m{\A/[A-Za-z0-9_./-]+\z};
    my $perl = realpath($^X) or fail('cannot resolve Perl');
    fail('unsafe Perl path') unless $perl=~m{\A/[A-Za-z0-9_./-]+\z};
    return "[Unit]\nDescription=DXSpider DXCluster service\nAfter=network.target\n\n[Service]\nType=simple\nUser=$u\nGroup=$g\nWorkingDirectory=$physical/perl\nExecStart=$perl -w $physical/perl/cluster.pl\nKillMode=control-group\nStandardOutput=null\nRestart=always\n\n[Install]\nWantedBy=multi-user.target\n";
}

# Use the same verified POSIX credential drop as the filesystem worker.
# No setpriv executable or version-specific --reset-env option is required.
# This prefix is used only for the clean-install traversal and DB setup.
sub install_account_prefix {
    my ($uid, $gid) = @_;
    fail('invalid non-root installation credentials') unless $> == 0
        && defined($uid) && defined($gid) && $uid =~ /\A[0-9]+\z/ && $gid =~ /\A[0-9]+\z/
        && $uid>0 && $gid>0;
    my @pw = getpwuid($uid);
    fail('unknown installation account') unless @pw && $pw[2] == $uid;
    my $groups = capture('id', '-G', '--', $pw[0]);
    fail('invalid account group list') unless $groups =~ /\A\d+(?:[ \t]+\d+)*\s*\z/;
    my @gids = grep {length} split /\s+/, $groups;
    fail('account is not a member of the installation group') unless grep {$_ == $gid} @gids;
    my $drop = <<'DROP';
use strict;
use warnings;
use POSIX ();
my ($uid, $gid, $name, $home, $shell, $groups) = splice(@ARGV,0,6);
die "invalid isolated account arguments\n" unless $> == 0 && $uid>0 && $gid>0 && @ARGV;
my @gids = split /,/, $groups;
$) = join(' ', $gid, @gids);
$( = $gid;
POSIX::setgid($gid) == 0 or die "isolated account setgid failed\n";
POSIX::setuid($uid) == 0 or die "isolated account setuid failed\n";
open my $fh, '<', '/proc/self/status' or die "cannot verify isolated account credentials\n";
my $status = do { local $/; <$fh> }; close $fh;
die "isolated account credentials not permanently dropped\n" unless
    $status =~ /^Uid:\s+$uid\s+$uid\s+$uid\s+$uid\s*$/m
    && $status =~ /^Gid:\s+$gid\s+$gid\s+$gid\s+$gid\s*$/m
    && $status =~ /^CapEff:\s+0+\s*$/m && $status =~ /^CapPrm:\s+0+\s*$/m
    && $< == $uid && $> == $uid && 0+$( == $gid && 0+$) == $gid;
my ($actual) = $status =~ /^Groups:[ \t]*(.*)$/m;
my %expected = map {$_ => 1} @gids;
my %actual = map {$_ => 1} grep {length} split /\s+/, ($actual//'');
die "isolated account supplementary group mismatch\n" unless defined($actual)
    && keys(%expected) == keys(%actual) && !grep {!$actual{$_}} keys %expected;
%ENV = (PATH=>'/usr/sbin:/usr/bin:/sbin:/bin', LC_ALL=>'C', HOME=>$home,
    USER=>$name, LOGNAME=>$name, SHELL=>$shell);
exec {$ARGV[0]} @ARGV or die "isolated account exec failed: $!\n";
DROP
    return ($^X, '-e', $drop, '--', $uid, $gid, $pw[0], $pw[7], $pw[8], join(',', @gids));
}

# Password entry is owned by the native PAM-aware passwd utility. Connect
# directly to the controlling terminal; the technical log is never its IO.
sub install_password_terminal {
    open my $tty, '+<', '/dev/tty' or fail('new SYSOP account requires an interactive terminal for password setup');
    fail('new SYSOP account requires an interactive terminal for password setup') unless -t $tty;
    return $tty;
}

sub install_set_account_password {
    my ($user) = @_;
    install_account_name($user);
    my $tool = find_tool('passwd') or fail('passwd required for new SYSOP account');
    my $tty = install_password_terminal();
    ui_say("\nSet the password for the new SYSOP account ($user):\n");
    STDOUT->flush; STDERR->flush;
    my $pid = fork();
    fail('cannot start password setup') unless defined $pid;
    if (!$pid) {
        open STDIN, '<&', $tty or POSIX::_exit(126);
        open STDOUT, '>&', $tty or POSIX::_exit(126);
        open STDERR, '>&', $tty or POSIX::_exit(126);
        close $tty;
        exec {$tool} $tool, '--', $user or POSIX::_exit(127);
    }
    close $tty;
    waitpid($pid, 0) == $pid or fail('cannot wait for password setup');
    fail('SYSOP password setup did not complete; account retained, installation stopped') if $? != 0;
    ui_event('[ OK ] SYSOP password configured');
    return 1;
}

# Install publication is separate from update/restore: never consume an existing
# tree. File activation is journaled before renaming the candidate or creating
# the canonical alias. Retain new files on any ambiguous failure.

sub install_checkpoint {
    my ($plan, $state) = @_;
    $plan->{state} = $state;
    $plan->{updated} = time;
    atomic_write("$work/install-plan.json", $json->encode($plan)."\n");
    print "INSTALL STATE $state\n";
}

sub install_publish_tree {
    my ($cfg, $prepared, $account, $alias) = @_;
    my $dest = $cfg->{destination};
    path_check($alias);
    install_path_anchor($dest);
    fail('installation parent not prepared') unless -d dirname($dest);
    my $layout = transaction_layout($dest, $account->{uid});
    $home_fs = 0;
    my $dir = $prepared->{path};
    fail('untrusted prepared workspace') unless (realpath($dir)//'') eq $dir;
    my @st = lstat($dir);
    fail('unsafe installation workspace') unless @st && S_ISDIR($st[2]) && $st[4] == 0
        && !($st[2]&0077)
        && $st[0] == (stat(dirname($dest)))[0];
    $work = $dir;
    my $plan = $json->decode(read_file("$work/install-plan.json"));
    fail('installation preparation does not match selected settings')
        unless $plan->{state} eq 'STAGED'
        && $plan->{destination} eq $dest && $plan->{user} eq $cfg->{user}
        && $plan->{group} eq $cfg->{group} && $plan->{branch} eq $cfg->{branch}
        && $plan->{port} == $cfg->{port} && $plan->{startup} eq $cfg->{startup};
    my $tree = "$work/candidate";
    fail('candidate contents changed') unless manifest($tree, '.') eq $plan->{candidate_sha};
    fail('canonical alias already in use') if $alias ne $dest && exists_path($alias);
    my $parent = dirname($alias);
    while (1) {
        my @p = lstat($parent);
        fail('unsafe canonical alias ancestor') unless @p && S_ISDIR($p[2]) && $p[4] == 0
            && !($p[2]&0022);
        last if $parent eq '/';
        $parent = dirname($parent);
    }
    # Verify that the selected Unix account can traverse all parents before
    # assigning the candidate; never modify access to existing HOME directories.
    my @prefix = install_account_prefix($account->{uid}, $account->{gid});
    run(@prefix, '/usr/bin/test', '-x', dirname($dest));
    $plan->{candidate_id} = ident($tree);
    $plan->{alias} = $alias;
    $plan->{uid} = $account->{uid};
    $plan->{gid} = $account->{gid};
    $plan->{home_layout} = $layout->{home};
    ($owner, $group) = @$account{qw(uid gid)};
    install_checkpoint($plan, 'ASSIGNING');
    install_assign_tree($tree, $account->{uid}, $account->{gid});
    $plan->{assigned_sha} = manifest($tree, '.');

    if ($layout->{home}) {

        # All root writes to candidate contents have finished. Transfer the
        # private stage to the account before exposing only traversal of work.

        mkdir("$work/trees", 0700) or fail('create home installation data workspace');
        move_tree($tree, "$work/trees/candidate");
        chown($owner, $group,
            "$work/trees") == 1 or fail('assign home installation data workspace');
        sync_dir("$work/trees"); sync_dir($work);
        chmod(0711, $work) or fail('expose protected workspace traversal');
        sync_dir($work);
        $home_fs = 1;
        $tree = tree_work().'/candidate';
        install_home_data_check($work, $plan);
    }

    install_checkpoint($plan, 'ACTIVATING');
    fail('destination or alias occupied since preflight') if exists_path($dest) || ($alias ne $dest
        && exists_path($alias));
    owner_file_call(sub {
        fail('prepared tree identity or contents changed') unless same(ident($tree),
            $plan->{candidate_id}) && manifest($tree, '.') eq $plan->{assigned_sha};
        move_tree($tree, $dest);
        fail('published tree identity mismatch') unless same(ident($dest), $plan->{candidate_id})
            && manifest($dest, '.') eq $plan->{assigned_sha};
        return 1;
    });

    if ($alias ne $dest) {
        symlink($dest, $alias) or fail("create canonical alias: $!");
        sync_dir(dirname($alias));
    }

    fail('canonical alias does not resolve to selected installation')
        unless (realpath($alias)//'') eq $dest;
    $root = $dest;
    ($owner, $group) = @$account{qw(uid gid)};
    install_checkpoint($plan, 'PUBLISHED');
    return $plan;
}

# Recovery of a file-only publication; never remove an active tree, service,
# account, dependency or any unrelated alias. The failed tree is kept intact.

sub install_retain_failed_publication {
    my ($plan) = @_;
    fail('automatic file recovery unsafe after service configuration')
        unless $plan->{state} =~ /\A(?:ACTIVATING|PUBLISHED|DATABASE|DATABASE_READY)\z/;
    my ($dest, $alias) = @$plan{qw(destination alias)};
    my $tree = tree_work().'/candidate';
    my $failed = tree_work().'/failed-install';
    my $active = ident($dest);
    my $staged = ident($tree);
    my $saved = ident($failed);
    fail('ambiguous fresh installation tree identity') unless grep {same($_,
        $plan->{candidate_id})} ($active, $staged, $saved);
    fail('unexpected existing destination') if defined($active) && !same($active,
        $plan->{candidate_id});
    fail('unexpected candidate or failed tree') if (defined($staged)
        && !same($staged, $plan->{candidate_id})) || (defined($saved) && !same($saved,
        $plan->{candidate_id}));
    fail('multiple fresh installation trees') if grep(defined($_), ($active, $staged, $saved)) != 1;
    require_no_unknown_writers({}, $dest, $tree, $failed);
    if ($alias ne $dest && exists_path($alias)) {
        fail('canonical alias has changed; preserve it') unless -l $alias
            && (readlink($alias)//'') eq $dest;
        unlink($alias) or fail('cannot remove newly created alias');
        sync_dir(dirname($alias));
    }
    owner_file_call(sub {
        move_tree($dest, $failed) if defined($active);
        move_tree($tree, $failed) if defined($staged);
        return 1;
    });
    install_checkpoint($plan, 'FAILED_RETAINED');
    return 1;
}

sub install_fresh_db {
    my ($tree, $cfg) = @_;
    return owner_file_call(sub {install_fresh_db($tree, $cfg)}) if $home_fs && !$fs_child;
    fail('fresh database can only be created after canonical alias is set')
        unless (realpath('/spider')//'') eq $tree;
    fail('fresh database path is not the selected installation') unless $tree eq $root;
    my $data = "$tree/local_data";
    fail('unsafe local_data') unless -d $data && !-l $data;
    opendir my $dh, $data or fail('inspect new database directory');
    my @files = grep {$_ ne '.' && $_ ne '..' && $_ ne '.gitignore'
        && $_ ne '.cvsignore'} readdir $dh;
    closedir $dh;
    fail('fresh database initialization would overwrite existing data') if @files;
    # The actual DXUser initializer can import legacy data from data/ too.
    for my $dir ("$tree/data", $data) {
        for my $file (qw(
            users.v2 users.v3 users.v3j dxusers.db dxusers.db-wal dxusers.db-shm
            dxusers.db-journal
        )) {
            fail('existing user data found in clean installation') if exists_path("$dir/$file");
        }
    }
    fail('missing real create_sysop.pl') unless -f "$tree/perl/create_sysop.pl"
        && !-l "$tree/perl/create_sysop.pl";
    my @prefix = $fs_child?():install_account_prefix($owner, $group);
    run('timeout', '180', @prefix, 'env', 'DXSPIDER_ROOT=/spider', $^X,
        "$tree/perl/create_sysop.pl");
    my $db = "$data/dxusers.db";
    fail('create_sysop did not produce a regular SQLite database') unless -f $db && !-l $db;
    my ($ok, $raw) = capture_status('timeout', '30', @prefix, $^X, '-MDBI', '-MDBD::SQLite', '-e',
        'my ($db,$node,$sysop)=@ARGV; my $h=DBI->connect("dbi:SQLite:dbname=$db","","",{RaiseError=>1,PrintError=>0,sqlite_open_flags=>1}); my ($ok)=$h->selectrow_array("PRAGMA integrity_check"); die "integrity" unless $ok eq "ok"; for my $call ($node,$sysop) {my ($n)=$h->selectrow_array("SELECT count(*) FROM users WHERE call=?",undef,$call); die "missing identity" unless $n==1} $h->disconnect; print "OK\n";',
        $db, $cfg->{node}, $cfg->{sysop});
    fail('new user database failed integrity or identity verification') unless $ok
        && $raw eq "OK\n";
    return 1;
}

# The private-lab runner and authorized production UI use the same sequence.

sub install_publish_and_initialize {
    my ($cfg, $prepared, $account) = @_;
    my $plan;
    my $ok = eval {
        $plan = install_publish_tree($cfg, $prepared, $account, '/spider');
        fail('installed DXSSH gateway dependency check failed')
            unless dxssh_gateway_check($root, install_account_prefix($account->{uid}, $account->{gid}));
        install_checkpoint($plan, 'DATABASE');
        install_fresh_db($root, $cfg);
        install_checkpoint($plan, 'DATABASE_READY');
        1;
    };
    if (!$ok) {
        my $err = $@;
        # The state and identity were persisted before publication. Never
        # discard an incomplete candidate or remove an unrelated destination.
        my $recover_ok = eval {
            if (defined($work) && $work eq $prepared->{path}) {
                my $p = $json->decode(read_file("$work/install-plan.json"));
                install_retain_failed_publication($p)
                    if $p->{state} =~ /\A(?:ACTIVATING|PUBLISHED|DATABASE|DATABASE_READY)\z/;
            }
            1;
        };
        print STDERR "INSTALL RECOVERY REQUIRED: $@" unless $recover_ok;
        die $err;
    }
    return $plan;
}

# The service unit is a separate durable resource. Record its inode before
# publication, never replace an existing unit, and refuse unknown drop-ins.

sub install_service_name {
    return 'dxspider.service';
}

sub install_unit_path {
    return '/etc/systemd/system/'.install_service_name();
}

sub install_unit_file_identity {
    my ($path) = @_;
    my @s = lstat($path);
    return undef unless @s;
    fail('unsafe fresh service file') unless S_ISREG($s[2]) && $s[4] == 0 && !($s[2]&0022);
    return "$s[0]:$s[1]";
}

# Use both TCP listener tables, including IPv6, then probe a wildcard IPv4
# bind. A transient bind is closed immediately; no listening service is created.
sub install_port_available {
    my ($port, $occupied) = @_;
    return 0 unless defined($port) && $port =~ /\A[0-9]+\z/ && $port >= 1
        && $port <= 65535 && $port != 27754;
    $occupied //= {map {$_->{port}=>1} tcp_listeners()};
    return 0 if $occupied->{$port};
    my $probe = IO::Socket::INET->new(LocalAddr=>'0.0.0.0', LocalPort=>0+$port,
        Proto=>'tcp', ReuseAddr=>1);
    return 0 unless $probe;
    close $probe or fail('close temporary port probe');
    return 1;
}

sub install_default_port {
    my ($first) = @_;
    my $occupied = {map {$_->{port}=>1} tcp_listeners()};
    for my $p ($first..65535) {
        return $p if install_port_available($p, $occupied);
    }
    fail("no free Telnet port at or above $first");
}

sub install_port_input {
    while (1) {
        my $default = install_default_port(7300);
        my $v = ui_ask('IPv4 Telnet port', $default);
        return undef unless defined $v;
        if ($v !~ /\A[0-9]+\z/ || $v < 1 || $v > 65535 || $v == 27754) {
            print "  Invalid or reserved port. Please try again.\n";
            next;
        }
        return 0+$v if install_port_available($v);
        print "  Port $v is already in use or unavailable. Please select another port.\n";
    }
}

sub install_service_preflight {
    my ($cfg) = @_;
    fail('canonical /spider is already occupied') if exists_path('/spider');
    if (LIVE_ENABLED) {
        my @found = ui_discover(@scan_roots);
        fail('existing installation discovered: '.join(', ', @found)) if @found;
        my ($ok, $records) = service_catalogue();
        fail('complete systemd inventory unavailable') unless $ok;
        fail('existing DXSpider-family systemd service detected')
            if grep {scalar(service_entry_points($_))} @$records;
    }
    fail('installation destination already occupied') if exists_path($cfg->{destination});
    for my $p (all_pids()) {
        my $q = proc_info($p) or next;
        next unless manual_candidate($q);
        if (isolated_foreign_process($q)) {
            print "INSTALL PREFLIGHT: separate PID/mount/network namespaces; ignoring DXSpider PID $p for native process guard\n";
            next;
        }
        fail("existing DXSpider process detected (PID $p)");
    }
    # Manual installations also must not collide with a configured standard unit.
    for my $role (@start) {
        my $v = unit_info($role);
        fail("existing or unverified service: $role") unless $v->{ok}
            && ($v->{LoadState}//'') eq 'not-found' && unit_stopped($v);
    }
    fail('standard service file already exists') if exists_path(install_unit_path());
    ensure_protected_parents(dirname(install_unit_path()), 0) if $cfg->{startup} eq 'systemd';
    fail('Telnet port already in use or unavailable') unless install_port_available($cfg->{port});
    for my $l (tcp_listeners()) {
        fail('Telnet port already in use') if $l->{port} == $cfg->{port};
        fail('DXSpider internal port already in use') if $l->{port} == 27754;
    }
    return 1;
}

sub install_checked_service {
    my ($plan) = @_;
    my $path = install_unit_path();
    fail('service file identity changed') unless same(install_unit_file_identity($path),
        $plan->{service_id});
    fail('service file contents changed')
        unless sha256_hex(read_file($path)) eq $plan->{service_sha};
    my $v = unit_info('spider', install_service_name());
    fail('service association cannot be verified') unless unit_definition_ok($v)
        && ($v->{FragmentPath}//'') eq $path;
    my $drop = capture('timeout', '10', 'systemctl', 'show', install_service_name(),
        '--property=DropInPaths', '--value');
    fail('unexpected service drop-in') if $drop =~ /\S/;
    if (defined $plan->{unit_sha}) {
        fail('effective service definition changed') unless same($v->{unit_sha}, $plan->{unit_sha});
    }
    return $v;
}

sub install_start_systemd {
    my ($cfg, $plan) = @_;
    fail('fresh service requires initialized database') unless $plan->{state} eq 'DATABASE_READY';
    my $path = install_unit_path();
    my $dir = dirname($path);
    my $v = unit_info('spider', install_service_name());
    fail('service already exists; not replaced') unless !exists_path($path) && $v->{ok}
        && ($v->{LoadState}//'') eq 'not-found' && unit_stopped($v);
    ensure_protected_parents($dir, 1);
    my $raw = install_service_text($cfg, $root);
    my $temp = "$dir/.dxs-manager-".substr(random_token(), 0, 24).'.unit';
    write_file($temp, $raw);
    chmod(0644, $temp) or fail('service file chmod');
    open my $unit_fh, '<', $temp or fail('open new service file');
    $unit_fh->sync or fail('sync new service file');
    close $unit_fh or fail('close new service file');
    sync_dir($dir);
    $plan->{service_temp} = $temp;
    $plan->{service_id} = install_unit_file_identity($temp);
    $plan->{service_sha} = sha256_hex($raw);
    install_checkpoint($plan, 'SERVICE_WRITING');
    # link() fails if a different operator creates the unit in the meantime.
    link($temp, $path) or fail("publish service file: $!");
    sync_dir($dir);
    unlink($temp) or fail('remove service staging name');
    sync_dir($dir);
    install_checkpoint($plan, 'SERVICE_PUBLISHED');
    run('timeout', '30', 'systemctl', 'daemon-reload');
    $v = install_checked_service($plan);
    fail('new service unexpectedly active') unless unit_stopped($v);
    $plan->{unit_sha} = $v->{unit_sha};
    install_checkpoint($plan, 'SERVICE_STARTING');
    ui_event('Starting DXSpider service');
    run('timeout', $startup_timeout, 'systemctl', 'start', install_service_name());
    my $process_deadline = monotonic_now()+$startup_timeout;
    while (1) {
        $v = install_checked_service($plan);
        last if $v->{confirmed} && ($v->{ActiveState}//'') eq 'active';
        fail('new service failed to start') if ($v->{ActiveState}//'') =~ /\A(?:failed|inactive)\z/
            || monotonic_now() >= $process_deadline;
        sleep .25;
    }
    my $identity = wait_for_readiness('new DXSpider service', sub {
        $v = install_checked_service($plan);
        fail('new service failed to start') unless $v->{confirmed}
            && ($v->{ActiveState}//'') eq 'active';
        return unit_identity($v);
    }, sub {
        probe_unit('spider', {type => 'prompt', port => $cfg->{port},
            expect => 'login: '}, $v);
    }, 3);
    install_checkpoint($plan, 'SERVICE_ENABLING');
    run('timeout', '30', 'systemctl', 'enable', install_service_name());
    my $enabled = capture('timeout', '10', 'systemctl', 'is-enabled', install_service_name());
    fail('service not enabled') unless $enabled eq "enabled\n";
    $v = install_checked_service($plan);
    fail('service identity changed after enabling') unless $v->{confirmed}
        && unit_identity($v) eq $identity;
    $plan->{service_identity} = $identity;
    install_checkpoint($plan, 'INSTALL_COMMITTED');
    ui_event('[ OK ] DXSpider service started, verified and enabled');
    return 1;
}

# Undo only the unit published by this installation, then retain the tree.
# If unit identity or quiescence cannot be established, leave everything in place.

sub install_recover_service {
    my ($plan) = @_;
    my $path = install_unit_path();
    my $temp = $plan->{service_temp}//'';
    my $dir = dirname($path);
    fail('invalid unit staging path') unless $temp=~m{\A\Q$dir\E/\.dxs-manager-[0-9a-f]{24}\.unit\z};
    if (exists_path($path)) {
        fail('unknown service file; recovery requires review')
            unless same(install_unit_file_identity($path), $plan->{service_id})
            && sha256_hex(read_file($path)) eq $plan->{service_sha};
        run('timeout', '30', 'systemctl', 'daemon-reload');
        my $v = install_checked_service($plan);
        run('timeout', '90', 'systemctl', 'stop', install_service_name()) unless unit_stopped($v);
        fail('new service still running') unless unit_stopped(install_checked_service($plan));
        run('timeout', '30', 'systemctl', 'disable', install_service_name());
        install_checked_service($plan);
        install_checkpoint($plan, 'SERVICE_WITHDRAWING');
        unlink($path) or fail('cannot withdraw own service file');
        sync_dir($dir);
        run('timeout', '30', 'systemctl', 'daemon-reload');
    } elsif ($plan->{state} eq 'SERVICE_WITHDRAWING') {
        # A previous process may have unlinked our unit before daemon-reload.
        run('timeout', '30', 'systemctl', 'daemon-reload');
    }
    if (exists_path($temp)) {
        fail('unknown service staging file') unless same(install_unit_file_identity($temp),
            $plan->{service_id})
            && sha256_hex(read_file($temp)) eq $plan->{service_sha};
        unlink($temp) or fail('remove own service staging file');
        sync_dir($dir);
    }
    my $v = unit_info('spider', install_service_name());
    fail('service absence not confirmed') unless $v->{ok} && ($v->{LoadState}//'') eq 'not-found'
        && unit_stopped($v);
    install_checkpoint($plan, 'DATABASE_READY');
    install_retain_failed_publication($plan);
    return 1;
}

sub install_finish_startup {
    my ($cfg, $plan) = @_;
    fail('database not initialized') unless $plan->{state} eq 'DATABASE_READY';
    if ($cfg->{startup} eq 'manual') {
        install_checkpoint($plan, 'INSTALL_COMMITTED');
        ui_event('[ OK ] Installation ready; manual startup pending');
        return 1;
    }
    fail('unknown startup mode') unless $cfg->{startup} eq 'systemd';
    my $ok = eval {install_start_systemd($cfg, $plan); 1};
    return 1 if $ok;
    my $e = $@;
    my $r = eval {
        if ($plan->{state} =~ /\ASERVICE_/) {
            install_recover_service($plan);
        }
        elsif ($plan->{state} eq 'DATABASE_READY') {
            install_retain_failed_publication($plan);
        }
        1;
    };
    print STDERR "INSTALL RECOVERY REQUIRED: $@" unless $r;
    die $e;
}

# An occupied global command is preserved and reported, never overwritten.
sub install_aux_links {
    my ($physical, $dir, $alias) = @_;
    ensure_protected_parents($dir, 1);
    fail('canonical alias changed') unless (realpath($alias)//'') eq $physical;
    my %helpers = ('dx' => 'console.pl');
    opendir my $dh, "$physical/perl" or fail('cannot inspect console helpers');
    for my $name (readdir $dh) {
        $helpers{$name} = $name if $name =~  /\A[A-Za-z0-9_.-]+dbg\z/;
    }
    closedir $dh;
    my @warnings;
    for my $name (sort keys %helpers) {
        my $source = "$physical/perl/$helpers{$name}";
        my $target = "$alias/perl/$helpers{$name}";
        my $dest = "$dir/$name";
        if (!-f $source || -l $source || !-x $source) {
            push @warnings, "Helper unavailable: $name";
            next;
        }
        if (exists_path($dest)) {
            next if -l $dest && (readlink($dest)//'') eq $target;
            push @warnings, "Existing command preserved: $dest";
            next;
        }
        if (!symlink($target, $dest)) {
            push @warnings, "Helper not created: $dest ($!)";
            next;
        }
        sync_dir($dir);
    }
    return \@warnings;
}

sub install_execute {
    my ($cfg, $home, $actions) = @_;
    fail('production installation disabled') unless LIVE_ENABLED;
    fail('root required') unless $> == 0;
    # The global lock prevents two fresh installs racing for /spider or the
    # standard service. It is outside all account-managed directories.
    my $state_dir = manager_state_directory(1);
    my $guard = install_global_lock($state_dir);
    fail('previous installation requires recovery') if install_pending_read($state_dir);
    local $SIG{INT} = sub {fail('installation interrupted')};
    local $SIG{TERM} = sub {fail('installation terminated')};
    my @pw = getpwnam($cfg->{user});
    install_service_text($cfg, $cfg->{destination}) if $cfg->{startup} eq 'systemd';
    install_parent_plan($cfg->{destination}, $home, @pw?$pw[2]:undef);
    install_service_preflight($cfg);
    my @gr = getgrnam($cfg->{group});
    my $member = @pw && @gr && ($pw[3] == $gr[2] || grep {$_ eq $cfg->{user}} split /\s+/,
        $gr[3]//'');
    my $account_commands = install_account_commands($cfg, @pw?\@pw:undef, @gr?\@gr:undef, $member);
    for my $cmd (@$account_commands) { fail("missing account tool $cmd->[0]") unless find_tool($cmd->[0]); }
    fail('missing account tool id') unless find_tool('id');
    if (!@pw) {
        fail('passwd required for new SYSOP account') unless find_tool('passwd');
        my $tty = install_password_terminal(); close $tty;
    }
    my $anchor = install_path_anchor($cfg->{destination});
    my $scratch = "$anchor/.dxs-dependencies-".substr(random_token(), 0, 24);
    mkdir($scratch, 0700) or fail('cannot create dependency workspace');
    sync_dir($anchor);
    $root = "$anchor/.dxs-install-space";
    my ($mb, $mn) = capacity_margin(0, 0);
    capacity_check($mb, $mn, 1);
    ui_event('Installing and verifying required dependencies');
    install_dependencies($actions, $scratch,undef,1);
    ui_event('[ OK ] Runtime and DXSSH dependencies verified');
    fail('custom branch not confirmed at primary source')
        if !standard_branch($cfg->{branch}) && !remote_head((source_urls())[0], $cfg->{branch});
    install_service_preflight($cfg);
    ui_event('Preparing SYSOP account and group');
    my $account = install_create_accounts($cfg);
    ui_event('[ OK ] SYSOP account and group ready');
    # Verify the actual account execution before downloading or publishing.
    run(install_account_prefix($account->{uid}, $account->{gid}), '/usr/bin/true');
    fail('required DXSSH dependencies missing under new installation account')
        unless dxssh_runtime_check(install_account_prefix($account->{uid}, $account->{gid}));
    if ($account->{new_account}) {
        install_set_account_password($cfg->{user});
    }
    fail('created account HOME differs from selected default') if $account->{new_account}
        && under($cfg->{destination}, $home) && $account->{home} ne $home;
    install_account_parent($cfg->{destination}, $account);
    ui_event('Downloading and configuring DXSpider');
    my $prepared = install_prepare_candidate($cfg);
    ui_event('[ OK ] Candidate verified and configured');
    install_service_preflight($cfg);
    install_pending_register($state_dir, $prepared, $cfg->{destination});
    my $plan = install_publish_and_initialize($cfg, $prepared, $account);
    ui_event('[ OK ] User database initialized and verified');
    install_finish_startup($cfg, $plan);
    install_pending_clear($state_dir, '/spider');
    my $warnings = eval {install_aux_links($cfg->{destination}, '/usr/local/bin', '/spider')};
    $warnings = ['Console helpers not configured: '.$@] if $@;
    ui_event('[WARNING] '.ui_safe($_)) for @$warnings;
    return {plan => $plan, prepared => $prepared, account => $account, warnings => $warnings};
}

sub install_required_input {
    my ($prompt, $default, $validator, $optional) = @_;
    while (1) {
        # An empty line is input; only EOF cancels. Preserve defaults.
        my $v;
        if (defined $default) { $v = ui_ask($prompt, $default); }
        else {
            print "\n$prompt: ";
            $v = <STDIN>;
            if (defined $v) { chomp $v; $v =~ s/\r$//; }
        }
        return undef unless defined $v;
        if ($v !~ /\S/ && $v !~ /[\x00-\x1f\x7f]/) {
            return '' if $optional;
            print "  Required value. Please try again.\n";
            next;
        }
        my $ok = eval { $validator ? $validator->($v) : (length($v)
            && $v !~ /[\x00-\x1f\x7f]/ ? $v : fail('invalid value')) };
        return $ok if defined($ok) && !$@;
        print "  Invalid value. Please try again.\n";
    }
}

sub ui_install {
    my (@found) = @_;
    ui_section('EXISTING INSTALLATIONS');
    if (@found) {
        print "  Existing installations will not be overwritten:\n";
        print '  ', ui_safe($_), "\n" for @found;
        print "\n  DXSpider uses /spider in its source. A second independent\n  running instance cannot be assumed safe.\n";
        if (LIVE_ENABLED) {
            print "  Installation cancelled. Use Update for an existing node.\n";
            return 1;
        }
        return 0 unless ui_yes('Prepare a separate installation without activating it?', 0);
    } else {
        print "  No DXSpider installation detected.\n";
    }
    ui_section('INSTALLATION SETTINGS');
    my %c;
    $c{user} = install_required_input('System user', 'sysop', \&install_account_name); return 0
        unless defined $c{user};
    $c{group} = install_required_input('System group', 'spider', \&install_account_name); return 0
        unless defined $c{group};
    my @pw = getpwnam($c{user});
    my $home = @pw?$pw[7]:"/home/$c{user}";
    $c{destination} = install_required_input('Installation directory', "$home/spider",
        sub {install_path_anchor($_[0]); return $_[0]}); return 0 unless defined $c{destination};
    $root = $c{destination};
    ui_open_log('install');
    while (1) {
        $c{branch} = install_required_input('Branch (mojo, test or other existing branch)', 'mojo',
            sub {fail('invalid branch') unless valid_branch($_[0]); return $_[0]});
        return 0 unless defined $c{branch};
        last if standard_branch($c{branch});
        unless (find_tool('git') && find_tool('timeout')) {
            print "  Custom branch verification deferred until Git is available.\n";
            last;
        }
        my ($ok) = ui_step("Checking remote branch $c{branch}", sub {
            fail('branch not found or primary remote unavailable')
                unless remote_head((source_urls())[0], $c{branch});
            return 1;
        });
        last if $ok;
        print "  Branch '$c{branch}' could not be verified at the primary remote. Try again.\n";
    }
    my $os_text = optional_read('/etc/os-release');
    my ($os, $actions) = eval { install_distro($os_text) };
    if (!defined $actions) {
        ($os) = $os_text =~ /^PRETTY_NAME="?([^"\n]+)"?$/m;
        $os //= 'Unknown distribution';
        print "  Automatic package installation is not configured for this distribution.\n";
        print "  Installation is possible if required tools and modules are already present.\n";
    }
    print {$ui_log} 'Distribution actions: ', $json->encode(defined($actions)
        ? install_dependency_commands($actions) : []), "\n";
    ui_section('DXCLUSTER CONFIGURATION');
    for my $item (['node', 'DXCluster node callsign', \&install_callsign], ['sysop',
        'SYSOP callsign',
        sub {my $a = install_callsign($_[0]); fail('must differ from node') if $a eq $c{node};
        return $a}], ['name', 'SYSOP name'], ['email', 'Email address', undef, 1], ['locator',
        'Six-character Maidenhead locator', sub {return (install_locator_center($_[0]))[0]}, 1],
        ['qth', 'QTH', undef, 1]) {
        $c{$item->[0]} = install_required_input($item->[1], undef, $item->[2], $item->[3]); return 0
            unless defined $c{$item->[0]};
    }
    $c{port} = install_port_input(); return 0 unless defined $c{port};
    $c{startup} = install_required_input('Startup (systemd or manual)', 'systemd',
        sub {fail('invalid startup type') unless $_[0] =~ /\A(?:systemd|manual)\z/; return $_[0]});
        return 0 unless defined $c{startup};
    ui_section('INSTALLATION PLAN');
    print {$ui_log} 'Install configuration: ',
        $json->encode({map {$_ => $c{$_}} qw(destination user group branch node sysop locator port startup)}), "\n";
    printf "  %-18s %s\n", 'Distribution:', ui_safe($os);
    printf "  %-18s %s\n", 'Installation:', ui_safe($c{destination});
    printf "  %-18s %s:%s\n", 'User/group:', $c{user}, $c{group};
    printf "  %-18s %s\n", 'Branch:', $c{branch};
    printf "  %-18s %s\n", 'Telnet port:', $c{port};
    printf "  %-18s %s\n", 'Startup:', $c{startup};
    print length($c{locator}) ? "\n  Latitude/longitude use the locator centre (DXBearing formula).\n" : "\n  No locator supplied; latitude/longitude remain undefined. Configure them later.\n";
    print "  Exact download size will be measured after cloning.\n";
    print "  Only candidate preparation is enabled. No accounts, packages,\n  symlinks, databases or services will be created on the host.\n" unless LIVE_ENABLED;
    my $managed = eval { install_parent_plan($c{destination}, $home, @pw?$pw[2]:undef); 1 };
    if (!$managed) {
        print "\n  Activation is blocked: the selected physical directory does not meet\n  the protected transaction layout requirements. HOME permissions will not be changed.\n";
        print {$ui_log} "INSTALL LAYOUT BLOCK: $@" if $ui_log;
    }
    if (LIVE_ENABLED) {
        return 1 unless $managed;
        print "\n  The manager will install required system packages (including DXSSH dependencies), verify\n  Perl modules, prepare the SYSOP account, configure the node and initialize its database.\n";
        print "  DXSpider will be enabled and started by systemd.\n" if $c{startup} eq 'systemd';
        print "  Manual startup will remain pending.\n" if $c{startup} eq 'manual';
        print "  DXWeb and DXWeb Admin are not installed by this operation.\n  Packages and accounts created during installation are retained on failure.\n";
        return 0 unless ui_yes('Perform clean installation now?', 0);
        ui_section('INSTALLING DXSPIDER');
        my ($ok, $result, $error) = ui_step('Running clean installation', sub {install_execute(\%c, $home,
            $actions)});
        ui_section('INSTALLATION RESULT', 0);
        unless ($ok) {
            $error //= 'Unknown installation error';
            $error =~ s/\s+\z//;
            ui_result('[FAIL] Installation did not complete');
            print '  Reason: ', ui_safe($error), "\n";
            print '  Installation path: ', (exists_path($c{destination})?'PRESENT':'ABSENT'), "\n";
            print '  Canonical /spider: ', (exists_path('/spider')?'PRESENT':'ABSENT'), "\n";
            my $pending = eval {install_pending_read(manager_state_directory(0))};
            if ($@) { print "  Recovery status: UNKNOWN; inspect technical log\n"; }
            elsif ($pending) { print "  Recovery status: pending installation journal; use Restore\n"; }
            else { print "  Recovery status: no pending installation journal\n"; }
            print "  Packages/accounts already created, if any, are retained.\n";
            return 1;
        }
        $ui_outcome='success';
        ui_result('[ OK ] DXSpider installed successfully');
        print '  Installation: ', ui_safe($c{destination}), "\n";
        print '  Version/build: ', ui_safe($result->{prepared}{describe}), "\n";
        print '  DXSpider: ', ($c{startup} eq 'systemd'?'RUNNING (systemd)':'MANUAL START PENDING'),
            "\n";
        print "  New SYSOP account: password configured.\n" if $result->{account}{new_account};
        print "  WARNING: ", ui_safe($_), "\n" for @{$result->{warnings}//[]};
        return 0;
    }
    return 0 unless ui_yes('Download and prepare the configured candidate?', 0);
    ui_section('PREPARING INSTALLATION');
    my ($ok, $result) = ui_step('Preparing clean installation candidate',
        sub {install_prepare_candidate(\%c)});
    return 1 unless $ok;
    print '  Verified candidate version: ', ui_safe($result->{describe}), "\n";
    print '  Candidate size: ', ui_gib($result->{bytes}), "\n";
    print '  Private staging directory: ', ui_safe($result->{path}), "\n";
    $ui_outcome='preview';
    ui_result('[SKIPPED] System installation is not enabled.');
    return 0;
}

# ==========================================================================
# 20. Interactive entry point
# ==========================================================================

sub ui_finish {
    my ($status) = @_;
    my $label = $status ? 'OPERATION FAILED'
        : $ui_outcome eq 'success' ? 'OPERATION COMPLETED SUCCESSFULLY'
        : $ui_outcome eq 'preview' ? 'PREVIEW COMPLETED - NO ACTIVATION'
        : 'OPERATION CANCELLED';
    ui_section($label, 0);
    print {$ui_log} "RESULT exit=$status finished=", time, "\n" if $ui_log;
    print "  Operation log: $ui_logpath\n" if $ui_logpath;
    return $status;
}

sub interactive {
    print "\n==============================================================\n";
    print " DXSpider Manager ", VERSION, " - Installation, update, backup and restore\n";
    print "==============================================================\n";
    print LIVE_ENABLED ? " LIVE\n" : " PREVIEW - preparation only\n";
    my ($os) = optional_read('/etc/os-release') =~  /^PRETTY_NAME="?([^"\n]+)"?$/m;
    print ' OS: ', ui_safe($os // 'unknown'), "\n Perl: $^V\n";

    while (1) {
        ui_section('MAIN MENU');
        print "  [I] Install DXSpider\n  [U] Update DXSpider\n";
        print "  [B] Backup DXSpider\n  [R] Restore previous installation or backup\n  [Q] Quit\n\n";
        my $a = ui_ask('Select operation', 'U');
        return 0 if !defined($a) || $a =~  /^q$/i;
        unless ($a =~  /^[iubr]$/i) {
            print "Invalid option.\n";
            next;
        }
        $ui_outcome='cancelled';
        my $action = $a =~ /^i$/i ? 'install' : $a =~ /^u$/i ? 'update' : $a =~ /^b$/i ? 'backup' : 'restore';
        my $state_dir;
        my $pending;
        my $pending_ok = eval {
            $state_dir = manager_state_directory(0);
            $pending = install_pending_read($state_dir);
            1;
        };
        if (!$pending_ok) {
            ui_result('[FAIL] '.ui_safe($@ =~ s/[\r\n]+\z//r));
            return ui_finish(1);
        }
        if ($pending) {
            $root = $pending->{destination};
            ui_open_log($action);
            ui_section('INTERRUPTED INSTALLATION');
            print '  Installation: ', ui_safe($root), "\n  Workspace: ",
                ui_safe($pending->{workspace}),
                "\n";
            my $r = 1;
            if ($action ne 'restore') {
                print "  Select Restore to recover this installation before another operation.\n";
            } elsif (!LIVE_ENABLED) {
                print "  Production recovery is unavailable in preview mode. No changes made.\n";
            } elsif (ui_yes('Recover interrupted installation and retain its files?', 0)) {
                my ($ok, $status) = ui_step('Recovering interrupted installation', sub {
                    my $guard = install_global_lock($state_dir);
                    my $now = install_pending_read($state_dir);
                    fail('pending installation changed') unless $now && same($now->{workspace_id},
                        $pending->{workspace_id});
                    return install_recover_registered($state_dir, '/spider');
                });
                print "  Recovery result: $status\n" if $ok;
                $r = $ok?0:1;
                $ui_outcome='success' if $ok;
            } else { $r = 0; }
            return ui_finish($r);
        }
        ui_section('SELECT INSTALLATION');
        print "Detecting DXSpider installations...\n";
        my @found = ui_discover(@scan_roots);
        if ($action eq 'install') {
            my $r = 0;
            my $ok = eval { $r = ui_install(@found); 1 };
            if (!$ok) {
                ui_result('[FAIL] '.ui_safe($@ =~ s/[\r\n]+\z//r));
                $r = 1;
            }
            return ui_finish($r);
        }
        if ($action eq 'restore') {
            my %seen = map {$_ => 1} @found;
            for my $p (ui_standard_paths(), $installation, @scan_roots) {
                my $r = ui_recovery_path($p);
                next unless defined($r) && !$seen{$r}++;
                push @found, $r;
                $ui_discovery_reason{$r}{'interrupted transaction'} = 1;
            }
        }
        my $selected;
        $selected = ui_choose_for($action eq 'restore'?'recovery':$action, @found);
        next unless defined $selected;

        # Once an operation is selected and executed, return to the shell.
        my $result = 0;
        my $ok = eval {
            $fixture = 0;
            $root = $selected;
            $work = undef;
            $j = undef;
            $normalize_update = 0;
            ui_open_log($action);
            if ($action eq 'update') {
                my ($iok, $info) = ui_step('Detecting installation identity',
                    sub { installation_identity($root) });
                fail('installation identity detection failed') unless $iok;
                print {$ui_log} 'IDENTITY ', $json->encode($info), "\n";
                my $confirmed = ui_confirm_identity($info);
                fail('installation identity is ambiguous or incompatible') if @{$info->{errors}};
                if (!$confirmed) {
                    print {$ui_log} "RESULT cancelled during identity confirmation\n";
                    print "  Cancelled. No installation changes made.\n";
                    $ui_outcome='cancelled';
                    return 1; # exit eval successfully; ui_finish runs once after eval
                }
                my $now = identity_stat("$selected/perl/cluster.pl", 0);
                fail('cluster.pl identity changed during selection') unless $now
                    && $json->encode($now) eq $json->encode($info->{columns}[2]);
                return 1 unless ui_check_home_layout($selected, $info->{target}[0]);
                $root = validate_root($selected, 0, $info->{target});
                $normalize_update = 1;
            } else {
                my $identity = identity_stat("$selected/perl/cluster.pl", 0);
                return 1 if $action ne 'backup' && $identity && !ui_check_home_layout($selected, $identity->[0]);
                $root = validate_root($selected, 1, undef,
                    $action eq 'backup'?'backup':$action eq 'restore'?'backup-recovery':'');

            }
            if ($action eq 'restore') {
                $result = ui_restore();
            } elsif ($action eq 'backup') {
                $result=ui_backup();
            } else {
                my ($read_ok, $v) = ui_step('Reading installed Git version', sub {
                    my $version = ui_revision($root);
                    print $json->encode($version), "\n";
                    return $version;
                });
                fail('cannot read installed version') unless $read_ok;
                ui_section('INSTALLED VERSION');
                print "Selected installation: ", ui_safe($root), "\n";
                print "  Installed branch: ", ui_safe($v->{branch}), "\n";
                print "  Installed version/build: ", ui_safe($v->{describe}), "\n";
                print "  Installed revision: ", substr(ui_safe($v->{head}), 0, 12), "\n";
                $result = ui_update_plan($v) // 0;
            }
            1;
        };
        if (!$ok) {
            ui_result('[FAIL] ' . ui_safe($@ =~ s/[\r\n]+\z//r));
            $result = 1;
        }
        return ui_finish($result);
    }
}


# ==========================================================================
# 21. Command line help and dispatch
# ==========================================================================

# Read-only compatibility audit. Run all independent checks without staging,
# acquiring a transaction lock, changing services, or authorizing activation.
sub compatibility_check {
    fail('root required for complete compatibility check') unless $> == 0;
    fail('compatibility check must not enable activation') if LIVE_ENABLED;
    my $selected = ui_installation($installation);
    fail('not a configured DXSpider installation') unless defined $selected;
    $root = $selected;
    $fixture = 0;
    $work = undef;
    $j = undef;
    my ($blocks, $deferred) = (0, 0);
    my $report = sub {
        my ($state, $label, $message) = @_;
        ++$blocks if $state eq 'BLOCK';
        ++$deferred if $state eq 'DEFERRED';
        print "[$state] $label", length($message//'') ? ': '.ui_safe($message) : '', "\n";
    };
    my $check = sub {
        my ($label, $cb) = @_;
        my $result;
        my $ok = eval { $result = $cb->(); 1 };
        if (!$ok) { my $err = $@; chomp $err; $report->('BLOCK', $label, $err); return; }
        $report->('PASS', $label, '');
        return $result;
    };
    print 'DXSpider Manager ', VERSION, " COMPATIBILITY CHECK\nInstallation: $root\n";
    print "No service stop/start, Git download, transaction or installation writes. Local endpoint probes may create normal service log entries.\n";
    $check->('Protected manager state', sub {
        my $d = manager_state_directory(0);
        fail('pending clean installation requires recovery') if defined($d) && install_pending_read($d);
        return 1;
    });
    my ($inv, $ib);
    my $info = $check->('Identity inventory', sub {
        ($inv, $ib) = service_inventory();
        return installation_identity($root, $inv, $ib);
    });
    if ($info) {
        identity_table($info);
        print 'Startup: ', ui_safe($info->{startup}), ' PID=', ($info->{pid}//'-'), "\n";
        print 'Account HOME: ', ui_safe($info->{home}), "\n";
        $report->('BLOCK', 'Identity/control', $_) for @{$info->{errors}};
        $report->('PASS', 'Identity/control', 'matching verified identities') unless @{$info->{errors}};
    }
    my $layout_ok;
    if ($info && $info->{target}) {
        $layout_ok = $check->('Physical path, account and transaction ancestry', sub {
            $root = validate_root($root, 0, $info->{target});
            return 1;
        });
    } else { $report->('DEFERRED', 'Filesystem checks', 'no resolved account'); }
    if ($layout_ok) {
        $check->('Required tools', sub { tools_check(); return 1; });
        $check->('Persistent directories and mount boundaries', sub {
            no_mounts($root);
            for my $d (@persistent) { fail("missing/unsafe $d") unless -d "$root/$d" && !-l "$root/$d"; }
            fail('missing or unsafe DXVars.pm') unless -f "$root/local/DXVars.pm" && !-l "$root/local/DXVars.pm";
            return 1;
        });
        $check->('Previous transaction', sub {
            my ($w, $old) = ui_journal();
            if ($old) {
                my $state = $old->{state}//'unknown';
                print "Existing transaction: ", ui_safe($state), "\n";
                fail('previous transaction requires recovery/reconciliation')
                    if $state !~ /\A(?:PLANNED|STAGED|COMMITTED|ROLLED_BACK)\z/
                    || ($old->{reconciliation}{status}//'') eq 'REVIEW_REQUIRED';
            }
            return 1;
        });
        $check->('Ownership and access (candidate normalization)', sub { normalization_preflight($root, 0) });
        my $ba = eval {backup_preflight($root,0,0)};
        if ($ba) {
            $report->('PASS', 'Additional ZIP backup access', 'numeric source ownership recorded in archive');
        } else {
            my $err = $@; chomp $err;
            $report->('DEFERRED', 'Additional ZIP backup access', $err);
        }
        $check->('Installed Git and local modifications', sub {
            my $v = ui_revision($root);
            print 'Revision: ', ui_safe($v->{branch}), ' ', ui_safe($v->{describe}), ' ', ui_safe($v->{head}), "\n";
            my $d = installed_git_changes($root);
            my @tracked = ui_tracked_changes($d);
            $report->('DEFERRED', 'Local changes', scalar(@tracked).' tracked entries require operator review') if @tracked;
            return 1;
        });
        my $modules = eval {runtime_modules(1)};
        $report->($modules ? 'PASS' : 'DEFERRED', 'DXSpider runtime and DXSSH dependencies under installation account',
            $modules ? '' : 'missing or incompatible dependencies must be installed before updating');
        $backup = 0;
        $check->('Estimated space and inodes without additional backup', sub {
            my $c = ui_capacity(1); ui_capacity_table($c);
            fail('insufficient estimated capacity') unless $c->{fits}; return 1;
        });
        $backup = 1;
        my $cap = eval { ui_capacity(1) };
        if ($cap) {
            ui_capacity_table($cap);
            $report->($cap->{fits} ? 'PASS' : 'DEFERRED', 'Estimated capacity with optional backup', $cap->{fits} ? '' : 'insufficient; optional backup cannot be selected');
        } else { my $err = $@; chomp $err; $report->('DEFERRED', 'Capacity with optional backup', $err); }
        $backup = 0;
    }
    if ($inv) {
        for my $r (@start) {
            my $v = $inv->{$r};
            print 'UNIT ', $r, ' ', $json->encode({map {$_ => $v->{$_}} qw(name LoadState ActiveState MainPID User Group KillMode NeedDaemonReload ExecStart ControlGroup)}), "\n";
        }
        my $s = $check->('Service and listener inventory', sub { ui_services($inv, $ib) });
        if ($s) {
            my %verified;
            my $engine_deferred = 0;
            ui_service_table($s);
            $report->('BLOCK', 'Service policy', $_) for @{$s->{block}};
            for my $r (@start) {
                my $o = $s->{roles}{$r};
                next if $o->{after} =~ /\A(?:Remain stopped|SKIPPED)/;
                if ($o->{after} eq 'BLOCKED') { next; }
                my $p = eval { select_service_probe($r, $o) };
                if ($p) { $verified{$r} = $p; $report->('PASS', "Endpoint $r:$p->{port}", 'owned listener and functional response'); }
                else { $report->('BLOCK', "Endpoint $r", $@ || 'no verified functional endpoint'); }

            }
            if ($layout_ok && !$blocks && !$engine_deferred) {
                $check->('Read-only engine service plan', sub {
                    $j = {operation => 'update', normalize_update => 1};
                    local $approved_services = $s;
                    service_plan(\%verified);
                    return 1;
                });
                $j = undef;
            } else {
                $report->('DEFERRED', 'Engine service plan', 'requires all blocking checks and endpoint contracts to pass');
            }
        }
    }
    $report->('DEFERRED', 'Actual stop/start, candidate integrity, migration and rollback', 'require a real staged transaction; not executed by this check');
    print "RESULT blocks=$blocks deferred=$deferred; activation NOT authorized\n";
    return $blocks ? 2 : 0;
}

sub usage {
    print <<'HELP';
DXSpider Manager 2.0-rc35 — interactive install, update, backup and restore
  perl dxspider-manager.pl            Production menu; root and terminal required
  perl dxspider-manager.pl --preview  Preparation only (no service actions)
  perl dxspider-manager.pl --live     Explicit production mode (compatibility)
  --startup-timeout N  Readiness timeout in seconds (default 120; 5..3600)
  --mode interactive [--scan-root ABSOLUTE_DIR] [--installation PATH]
  Branch NAME: mojo, test or another supported branch at the primary remote.
  Names use ASCII letters/digits, _, -, ., +, / (max 200; Git ref rules apply).
  --mode compatibility-check --installation /spider (read-only comprehensive preflight)
  --mode host-plan --installation /spider --branch NAME [--backup] [--reserve-gib N]
  --mode integration-check --installation /spider --branch NAME [--check-remote] [--probe-config FILE]
      [--manual-launch-dir ABSOLUTE_DIR] [--spider-port N] [--web-port N] [--admin-port N]
  --mode prepare --installation /spider --branch NAME [--backup] [--accept-local-changes]
  --mode inspect --installation /spider
  --mode archive --installation /spider (retain a finished or unused transaction)
  --mode selftest|manual-selftest --base /root/dxs-updater-test-UNIQUE
  --mode systemd-selftest --base /root/dxs-updater-systemd-UNIQUE
  --mode systemd-fixture-cleanup --base /root/dxs-updater-systemd-UNIQUE/CASE
  --mode git-prepare-check --base /root/dxs-updater-git-UNIQUE --installation /spider --branch NAME
  --mode fixture-seed|fixture-prepare|fixture-update|fixture-recover|fixture-inspect|fixture-archive|fixture-stop --base ABSOLUTE_FIXTURE
  --mode update|recover : disabled; use the interactive menu and confirm
  --mode rehearse : disabled; no hot copy of real installation
Successful update/restore commits remove the temporary previous tree; verified ZIP backups remain in the installation account HOME. Use B for an on-demand backup and R to restore a trusted ZIP. Unresolved transactions and pre-RC5 trees are retained. Fixture paths must be newly created, private and outside /spider and /tmp.
HELP
}
# MAIN DISPATCH (test boundary)
if ($help) {
    usage();
    exit 0
}
fail('observation options only for integration-check or explicit update') if ($manual_launch_dir
    || $spider_port || $web_port || $admin_port) && $mode ne 'integration-check'
    && $mode ne 'update'
    && $mode ne 'fixture-update';
fail('invalid observation port') if grep {$_<0||$_>65535} ($spider_port, $web_port, $admin_port);
fail('invalid branch') unless valid_branch($branch);
fail('invalid startup timeout (5..3600 seconds)')
    unless $startup_timeout >= 5 && $startup_timeout <= 3600;
fail('invalid reserve') unless $reserve >= 0 && $reserve <= 1000;
fail('fault injection only in fixture') if length($fault) && $mode !~ /^fixture-/;
fail('--live and --preview are mutually exclusive') if $live_requested && $preview_requested;
fail('--live and --preview are restricted to the interactive menu')
    if ($live_requested || $preview_requested) && $mode ne 'interactive';
if ($mode eq 'interactive' && !$preview_requested) {
    fail('production menu requires root and an interactive terminal; use --preview for preparation')
        unless $> == 0 && -t STDIN && -t STDOUT;
    $live_enabled = 1;
}
if ($mode eq 'interactive') {
    exit interactive()
}
if ($mode eq 'worker') {
    worker();
    exit 0
}
if ($mode eq 'systemd-selftest') {
    tools_check();
    systemd_selftest();
    exit 0
}
if ($mode eq 'systemd-fixture-cleanup') {
    fixture_context();
    fail('not a systemd fixture') unless $systemd_fixture;
    systemd_fixture_cleanup();
    exit 0
}
if ($mode eq 'selftest') {
    tools_check();
    selftest();
    exit 0
}
if ($mode eq 'manual-selftest') {
    tools_check();
    manual_selftest();
    exit 0
}
if ($mode eq 'fixture-seed') {
    tools_check();
    fixture_seed();
    exit 0
}
if ($mode eq 'fixture-stop') {
    fixture_cleanup_workers();
    exit 0
}
if ($mode =~  /\Afixture-(?:prepare|update|recover|inspect|archive)\z/) {
    fixture_context();
    acquire($mode eq 'fixture-prepare');
    if ($mode eq 'fixture-prepare') {
        prepare()
    } elsif ($mode eq 'fixture-update') {
        do_update()
    } elsif ($mode eq 'fixture-recover') {
        do_recover()
    } elsif ($mode eq 'fixture-archive') {
        archive_tx()
    } else {
        inspect_tx()
    }
    exit 0
}
if ($mode eq 'git-prepare-check') {
    setup_live();
    git_prepare_check();
    exit 0
}
if ($mode eq 'rehearse') {
    fail('hot copy disabled; use isolated selftest; no real writers may be stopped')
}
if ($mode eq 'compatibility-check') {
    exit compatibility_check();
}
fail('unknown mode')
    unless $mode =~  /\A(?:host-plan|integration-check|prepare|inspect|archive|update|recover)\z/;
fail('production activation/recovery disabled; explicit approval and host validation required')
    if ($mode eq 'update' || $mode eq 'recover') && !LIVE_ENABLED;
setup_live();
if ($mode eq 'integration-check') {
    exit integration_check()
}
if ($mode eq 'host-plan') {
    print "DXSpider Updater ", VERSION,
        " HOST PLAN (read only)\nINSTALLATION $root\nBRANCH $branch\nOWNER uid=$owner gid=$group\nPERL $^V\n";
    my $os = optional_read('/etc/os-release');
    for my $line (split /\n/, $os) {
        print "OS $line\n" if $line =~  /\A(?:ID|VERSION_ID)=/
    }
    my ($blocked, $u) = host_inventory();
    my $ok = eval{
        tools_check();
        no_mounts($root);
        capacity(1);
        my $d = installed_git_changes($root);
        print 'LOCAL CHANGES outside persistence: ',
            length($d)?($d eq 'NO_GIT'?'NO_GIT':scalar(split /\0/, $d)):'none', "\n";
        1
    };
    print STDERR $@ unless $ok;
    print "REMOTE FRESHNESS UNKNOWN (host-plan does not contact remote)\n";
    print "RESULT BLOCK; live activation disabled; functional probes and manual restart must be validated\n";
    exit 2;
}
acquire($mode eq 'prepare');
if ($mode eq 'prepare') {
    prepare()
} elsif ($mode eq 'inspect') {
    inspect_tx()
} elsif ($mode eq 'archive') {
    archive_tx()
} elsif ($mode eq 'update') {
    do_update()
} else {
    do_recover()
}
