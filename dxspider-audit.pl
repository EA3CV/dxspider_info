#!/usr/bin/env perl

#
# dxspider-audit.pl
# DXSpider installation audit
#
# Kin EA3CV
# Version: 0.26 20261206
#
# Read-only diagnostic utility. No installation changes. Online version checks use temporary data.
#
# Recommended execution user: root.
# Running as an unprivileged user may limit diagnostic coverage.
#
# Become root and run the audit:
#   sudo -i    (or su -)
#   perl dxspider-audit.pl /spider
#
# Run the audit and save the report to a file:
#   perl dxspider-audit.pl /spider | tee dxspider-audit-EA3CV-9.txt
#
# Set DXSPIDER_AUDIT_OFFLINE=1 to disable external version checks.
# Linux; optional native tools are detected, not installed.
# Repository queries never request installation or upgrades.
# Replace EA3CV-9 with your node callsign.
# Replace /spider with your actual DXSpider installation path if different.
#

# ----------------------------------------------------------------------------
# Core modules
# ----------------------------------------------------------------------------

use strict;
use warnings;
use Cwd qw(abs_path);
use File::Find;
use File::Spec;
use POSIX qw(strftime);
use File::Temp qw(tempdir);
my $has_json = eval { require JSON::PP; 1 };
use version ();
use Fcntl ':mode';

# ----------------------------------------------------------------------------
# Configuration and audit state
# ----------------------------------------------------------------------------

my $VERSION = '0.26';
my $root;
my (@database_paths, %readiness);
my (%count, %owners, %modes);
my $total = 0;
my @process_owners;
my @process_inc;
my @opportunities;
my %module_packages;
my %os_release;
my $manager = "UNKNOWN";
my %web_pids;
my %sections;
my %findings;
my $section = "Installation";

# ----------------------------------------------------------------------------
# Common helpers
# ----------------------------------------------------------------------------

sub safe {
    my $s=defined $_[0] ? $_[0] : '';
    $s =~ s/([\x00-\x1f\x7f])/sprintf('\\x%02X',ord($1))/ge;
    return $s;
}
sub heading {
    my ($title) = @_;
    print "\n$title\n", '-' x 64, "\n";
}

sub report {
    my ($level, $msg, $quiet) = @_;
    $count{$level}++;
    $sections{$section}{$level}++;
    push @{$findings{$level}}, [$section, safe($msg)]
    if $level =~ /^(WARN|ERROR|UNKNOWN)$/;
    printf "%-7s %s\n", $level, safe($msg) unless $quiet;
}
sub owner {
    my ($u, $g) = @_;
    my $un = getpwuid($u);
    my $gn = getgrgid($g);
    return (defined $un?$un:$u).':'.(defined $gn?$gn:$g)." ($u:$g)";
}
sub capture {
    my @cmd=@_;
    local $ENV{LC_ALL} = "C";
    local $ENV{TZ} = "UTC";
    my $pid=open(my $fh,'-|');
    return undef unless defined $pid;
    if (!$pid) {
        open STDERR,'>','/dev/null';
        exec {$cmd[0]} @cmd or exit 127;
    }
    local $/;
    my $out=<$fh>;
    return undef unless close $fh;
    return defined($out)?$out:'';
}
sub git {
    local %ENV=%ENV;
    delete @ENV{grep { /^GIT_/ } keys %ENV};
    $ENV{GIT_OPTIONAL_LOCKS}=0;
    $ENV{GIT_TERMINAL_PROMPT}=0;
    return capture('git','-C',$root,'-c','core.fsmonitor=false','-c','core.untrackedCache=false',@_);
}
sub line {
    my $v=shift;
    return 'unknown' unless defined $v;
    $v =~ s/\s+$//;
    return $v;
}
sub redact_url {
    my $v=shift;
    $v =~ s{(://)[^/\s]*@}{${1}[redacted]\@}g;
    $v =~ s{[?#].*$}{};
    return $v;
}

# ----------------------------------------------------------------------------
# Installation and symbolic links
# ----------------------------------------------------------------------------

sub read_text {
    my ($path) = @_;
    open my $fh, '<', $path or return undef;
    local $/;
    return scalar <$fh>;
}

sub field {
    my ($name, $value) = @_;
    printf "%-25s : %s\n", $name, safe($value // 'unknown');
}

sub os_release_fields {
    my ($raw) = @_;
    my %data;
    for (split /\n/, $raw // '') {
        next unless /^(ID|ID_LIKE|VERSION_ID|VERSION_CODENAME|PRETTY_NAME|NAME|VARIANT|VARIANT_ID|VERSION)=(.*)$/;
        my ($key, $value) = ($1, $2);
        $value =~ s/^"(.*)"$/$1/ or $value =~ s/^'(.*)'$/$1/;
        $data{$key} = $value;
    }
    return %data;
}

sub command_available {
    my ($cmd) = @_;
    return scalar grep { -f "$_/$cmd" && -x _ } split /:/, ($ENV{PATH} // '');
}

sub detect_manager {
    my ($os) = @_;
    my $id = $os->{ID} // '';
    my $like = $os->{ID_LIKE} // '';
    my $family = "$id $like";
    return 'APT' if $family =~ /\b(?:debian|ubuntu|raspbian|linuxmint|devuan)\b/ && command_available('dpkg-query');
    return 'ZYPPER' if $family =~ /\b(?:suse|opensuse(?:-leap|-tumbleweed)?|sles)\b/ && command_available('rpm') && command_available('zypper');
    return 'RPM' if $family =~ /\b(?:fedora|rhel|centos|rocky|almalinux|ol|suse|opensuse)\b/ && command_available('rpm');
    return 'PACMAN' if $family =~ /\b(?:arch|manjaro)\b/ && command_available('pacman');
    return 'APK' if $family =~ /\balpine\b/ && command_available('apk');
    # On an unknown distribution, do not choose arbitrarily if multiple databases exist.
    my @found;
    push @found, 'APT' if command_available('dpkg-query') && -f '/var/lib/dpkg/status';
    push @found, (command_available('zypper') ? 'ZYPPER' : 'RPM') if command_available('rpm') && (-d '/var/lib/rpm' || -d '/usr/lib/sysimage/rpm');
    push @found, 'PACMAN' if command_available('pacman') && -d '/var/lib/pacman/local';
    push @found, 'APK' if command_available('apk') && -f '/lib/apk/db/installed';
    return @found == 1 ? $found[0] : 'UNKNOWN';
}

sub lifecycle_target {
    my ($os) = @_;
    my $id = $os->{ID} // '';
    my $release = $os->{VERSION_ID} // '';
    my %products = (debian=>'debian', ubuntu=>'ubuntu', fedora=>'fedora', rhel=>'rhel',
        rocky=>'rocky-linux', almalinux=>'almalinux', centos=>'centos', linuxmint=>'linuxmint',
        'opensuse-leap'=>'opensuse', opensuse=>'opensuse', alpine=>'alpine-linux', devuan=>'devuan',
        ol=>'oracle-linux', sles=>'sles');
    my $product = $products{$id};
    $product='amazon-linux' if $id eq 'amzn';
    $product='linuxmint' if $id eq 'lmde';
    if (($id eq 'linuxmint' || $id eq 'lmde') && ($id eq 'lmde' || join(' ',map {$os->{$_}//''} qw(NAME PRETTY_NAME VERSION VARIANT)) =~ /(?:LMDE|Debian Edition)/i)) { $release='lmde'.$release if $release =~ /^\d+$/; }
    my $note = '';
    if ($id eq 'raspbian' || ($id eq 'debian' && ($os->{PRETTY_NAME}//'') =~ /Raspberry Pi OS/i)) {
        $product = 'debian';
        $note = 'Debian base lifecycle only; Raspberry Pi OS follows Debian according to vendor policy';
    }
    if ($id eq 'centos' && join(' ', map { $os->{$_}//'' } qw(NAME PRETTY_NAME VARIANT VARIANT_ID)) =~ /stream/i) {
        $product = 'centos-stream';
    }
    return unless defined $product && $release =~ /^(?:\d+(?:\.\d+)*|lmde\d+)$/;
    # RHEL minor release entitlement and EUS are not inferred from major release dates.
    if ($product =~ /^(?:debian|rhel|rocky-linux|almalinux|centos|centos-stream|oracle-linux|fedora|devuan)$/) {
        $release =~ s/\..*$//;
    } elsif ($product =~ /^(?:ubuntu|alpine-linux)$/) {
        $release =~ s/^(\d+\.\d+)\..*$/$1/;
    }
    return ($product, $release, $note);
}

sub api_bool {
    my ($v) = @_;
    return undef unless ref($v) eq 'JSON::PP::Boolean';
    return $v ? 1 : 0;
}

sub lifecycle_classify {
    my ($r, $product) = @_;
    return ('UNKNOWN', 'Lifecycle response incomplete') unless ref($r) eq 'HASH';
    my $eol = api_bool($r->{isEol});
    my $eoas = api_bool($r->{isEoas});
    my $eoes = api_bool($r->{isEoes});
    return ('UNKNOWN', 'Security lifecycle not determined') unless defined $eol;
    if ($eol) {
        return ('EXTENDED SUPPORT', 'Standard security support ended; extended coverage not verified') if defined $eoes && !$eoes;
        return ('EOL - OBSOLETE OS', 'Published security support has ended') if !defined($eoes) || $eoes;
    }
    return ('LTS', 'Debian long-term security maintenance; package and architecture coverage varies') if $product eq 'debian' && $eoas;
    return ('MAINTENANCE', 'Active support ended; security maintenance remains') if $eoas;
    return ('SUPPORTED', 'Published security support remains active; host coverage not verified');
}

sub audit_lifecycle {
    heading('OPERATING SYSTEM LIFECYCLE');
    field('Distribution ID', $os_release{ID});
    field('Release', $os_release{VERSION_ID});
    my ($product, $release, $note) = lifecycle_target(\%os_release);
    my ($state, $reason) = ('UNKNOWN', 'Distribution or release not mapped to a lifecycle source');
    my $id=$os_release{ID}//'';
    if ($id =~ /^(?:arch|manjaro|endeavouros|opensuse-tumbleweed|opensuse-slowroll)$/ || ($id eq 'debian' && ($os_release{VERSION_CODENAME}//'') =~ /^(?:sid|testing|unstable)$/)) {
        ($state,$reason)=('ROLLING RELEASE','No fixed release EOL inferred; verify repository currency and security maintenance');
        undef $product;
    }
    if (defined $product) {
        my $url = "https://endoflife.date/api/v1/products/$product";
        field('Source', $url);
        field('Matched release cycle', $release);
        field('Release scope', 'Major release only; minor/EUS entitlement not checked') if $product eq 'rhel';
        field('Scope', $note) if length $note;
        if (online_enabled() && $has_json) {
            my $raw = capture('curl','-q','--fail','--silent','--connect-timeout','4','--max-time','10',$url);
            my $data = eval { JSON::PP::decode_json($raw // '') };
            my $result = ref($data) eq 'HASH' ? $data->{result} : undef;
            my @matches = ref($result) eq 'HASH' && ref($result->{releases}) eq 'ARRAY'
                ? grep { ref($_) eq 'HASH' && ($_->{name}//'') eq $release } @{$result->{releases}} : ();
            if (@matches == 1) {
                my $r = $matches[0];
                ($state,$reason) = lifecycle_classify($r,$product);
                field('Checked UTC', strftime('%Y-%m-%d %H:%M:%SZ',gmtime));
                my $labels = ref($result->{labels}) eq 'HASH' ? $result->{labels} : {};
                for my $pair (['eoasFrom','eoas','End of active support'],['eolFrom','eol','End of security support'],['eoesFrom','eoes','End of extended support']) {
                    my ($key,$phase,$fallback) = @$pair;
                    my $label = $labels->{$phase};
                    my $date_label = defined($label) && !ref($label) && length($label) ? "End: $label" : $fallback;
                    field($date_label, $r->{$key}) if defined $r->{$key} && !ref($r->{$key}) && $r->{$key} =~ /^\d{4}-\d{2}-\d{2}$/;
                }
                if (length $note) { field('Base lifecycle status', $state); $state = $state =~ /^EOL/ ? 'EOL - OBSOLETE BASE' : 'UNKNOWN'; $reason = 'Base lifecycle available; derivative coverage not independently verified'; }
            } else { $reason = defined $raw ? 'Release not uniquely matched in lifecycle response' : 'Lifecycle source unavailable (network, curl or HTTP error)'; }
        } else { $reason = online_enabled() ? 'JSON::PP unavailable in this Perl installation' : 'Online checks disabled'; }
    }
    field('Lifecycle status', $state);
    field('Assessment detail', $reason);
    $readiness{os_lifecycle} = $state;
    my $level = $state =~ /^(?:UNKNOWN|ROLLING RELEASE)$/ ? 'UNKNOWN' : $state =~ /^(?:EOL|EXTENDED)/ ? 'WARN' : 'OK';
    report($level, "OS lifecycle: $state; $reason");
    print "Lifecycle is release-level information, not proof of installed security patches or subscription entitlement.\n";
}

sub audit_host {
    heading('SYSTEM INFORMATION');
    my $os = read_text('/etc/os-release') // read_text('/usr/lib/os-release') // '';
    %os_release = os_release_fields($os);
    $manager = detect_manager(\%os_release);
    my $name = $os_release{PRETTY_NAME};
    field('Hostname', line(capture('hostname')));
    field('Operating system', $name);
    field('Kernel / architecture', line(capture('uname', '-srm')));
    my $cpu = read_text('/proc/cpuinfo') // '';
    my ($model) = $cpu =~ /^model name\s*:\s*(.+)$/m;
    my @cores = $cpu =~ /^processor\s*:/mg;
    field('CPU model', $model);
    field('Logical CPUs', scalar @cores || undef);
    field('Virtualization', line(capture('systemd-detect-virt')));
    my ($uptime) = (read_text('/proc/uptime') // '') =~ /^(\d+)/;
    field('Uptime', defined $uptime ? sprintf('%dd %02dh %02dm', int($uptime/86400), int($uptime/3600)%24, int($uptime/60)%60) : undef);
    field('Load averages', join(' ', (split /\s+/, read_text('/proc/loadavg') // '')[0..2]));
    field('UTC', strftime('%Y-%m-%d %H:%M:%SZ', gmtime));
    field('Timezone', line(capture('timedatectl','show','-p','Timezone','--value')));
    field('Clock synchronized', line(capture('timedatectl','show','-p','NTPSynchronized','--value')));
    audit_lifecycle();
    heading('MEMORY AND STORAGE');
    my %mem = (read_text('/proc/meminfo') // '') =~ /^(\w+):\s+(\d+) kB/mg;
    for my $key (qw(MemTotal MemAvailable SwapTotal SwapFree)) {
        field($key, defined $mem{$key} ? sprintf('%.2f GiB', $mem{$key}/1048576) : undef);
    }
    if ($mem{MemTotal} && defined $mem{MemAvailable}) {
        my $pct = 100*$mem{MemAvailable}/$mem{MemTotal};
        $readiness{ram_pct} = $pct;
        report($pct < 10 ? 'WARN' : 'OK', sprintf('Available RAM: %.1f%%', $pct));
    }
    if (defined $mem{SwapTotal} && defined $mem{SwapFree}) {
        field('Swap used', sprintf('%.2f GiB', ($mem{SwapTotal}-$mem{SwapFree})/1048576));
    }
    audit_system();
    heading('NETWORK INFORMATION');
    for my $query (['Interface addresses','-brief','address','show'], ['Default IPv4 route','-4','route','show','default'], ['Default IPv6 route','-6','route','show','default']) {
        my ($label,@args) = @$query;
        my $out = capture('ip', @args);
        field($label, defined $out ? 'local inventory' : 'unavailable');
        print safe($_), "\n" for split /\n/, ($out // '');
        print "(none)\n" if defined $out && $out !~ /\S/;
        print "\n";
    }
    field('Public IP', 'NOT CHECKED (no public-IP lookup)');
}

sub config_rhs {
    my ($src, $sigil, $var) = @_;
    my @v = $src =~ /^[ \t]*(?:our[ \t]+)?\Q$sigil\E(?:main::)?\Q$var\E[ \t]*=[ \t]*([^\n;]*);[ \t]*(?:\#.*)?$/mg;
    return @v == 1 ? $v[0] : undef;
}

sub audit_configuration {
    heading('DXSPIDER CONFIGURATION (static file inspection)');
    field('Installation input path', File::Spec->rel2abs($ARGV[0]));
    field('Installation real path', $root);
    my @paths = grep { -f $_ } map { "$root/$_/DXVars.pm" } qw(local perl);
    unless (@paths) { report('UNKNOWN', 'DXVars.pm not found'); return; }
    for my $path (@paths) {
        field('Configuration path', $path);
        field('Configuration real path', abs_path($path));
        my $src = read_text($path);
        unless (defined $src) { report('UNKNOWN', 'Cannot read DXVars.pm'); next; }
        my %bool;
        for my $pair (['Registration module','reg_enable'], ['Telegram enabled','reg_telegram_enable'], ['Email enabled','reg_email_enable'], ['XML enabled','do_xml'], ['Registration required','reqreg'], ['Password required','passwdreq']) {
            my ($label,$var) = @$pair;
            my $v = config_rhs($src,'$',$var);
            $bool{$var} = $v if defined $v && $v =~ /^[01]$/;
        }
        for my $pair (['Node callsign','mycall'], ['Sysop callsign','myalias']) {
            my ($label,$var) = @$pair;
            my $v = config_rhs($src,'$',$var) // '';
            field($label, $v =~ /^(['"])([A-Za-z0-9-]{2,16})\1$/ ? $2 : 'NOT RESOLVED');
        }
        for my $pair (['Debug categories','debug']) {
            my ($label,$var) = @$pair;
            my $v = config_rhs($src,'@',$var) // '';
            if ($v =~ /^qw\(([\w \t-]*)\)$/) {
                my @items = split ' ', $1;
                field($label, @items ? join(' ',@items) : '(empty)');
                field('Debug configured', @items ? '1 (ENABLED)' : '0 (DISABLED)') if $var eq 'debug';
            } else { field($label,'NOT RESOLVED'); }
        }
        for my $pair (['User database','userdsn'], ['Spot database','dsn']) {
            my ($label,$var) = @$pair;
            my $v = config_rhs($src,'$',$var) // '';
            if ($v =~ /^(['"])dbi:([A-Za-z0-9_]+):/i) {
                field($label,$2);
                if ($v =~ /^(['"])dbi:SQLite:dbname=([\w.\/\$-]+)\1$/i) {
                    my $db = $2;
                    $db =~ s/^\$root(?=\/)/$root/;
                    $db =~ s/^\$local_data(?=\/)/$root\/local_data/;
                    if ($db =~ m{^/} && $db !~ /\$/) {
                        push @database_paths, $db;
                        field("$label path",$db);
                        field("$label real path",abs_path($db) // 'NOT RESOLVED') if -e $db;
                    }
                }
            } else { field($label,'NOT EXPLICITLY RESOLVED'); }
        }
        for my $pair (['Registration module','reg_enable'], ['Telegram enabled','reg_telegram_enable'], ['Email enabled','reg_email_enable'], ['XML enabled','do_xml'], ['Registration required','reqreg'], ['Password required','passwdreq']) {
            my ($label,$var) = @$pair;
            if (($bool{reg_enable}//'') eq '1' && $var =~ /^(reqreg|passwdreq)$/) {
                field($label, ($var eq 'reqreg' ? '1' : '0').' (derived from registration policy)');
            } else {
                field($label, exists $bool{$var} ? $bool{$var}.($bool{$var} ? ' (ENABLED)' : ' (DISABLED)') : 'NOT EXPLICITLY RESOLVED');
            }
        }
        print "\n";
    }
    report('INFO', 'Values describe static configuration; runtime overrides and defaults are not evaluated.');
    report('INFO', 'Runtime overrides outside static inspection');
}

sub audit_system {
    heading('STORAGE AND PACKAGE CACHE');
    for my $check (['Space', '-Pk'], ['Inodes', '-Pi']) {
        my ($label, $option) = @$check;
        my $out = capture('df', $option, $root);
        my ($used, $free, $pct) = ($out // '') =~ /\s(\d+)\s+(\d+)\s+(\d+)%\s+[^\n]+\n?\z/;
        if (defined $pct) {
            $readiness{disk_free} = $free if $label eq "Space";
            $readiness{inode_free} = $free if $label eq "Inodes";
            $readiness{disk_pct} = $pct if $label eq "Space";
            my $level = $pct >= 95 ? 'WARN' : $pct >= 80 ? 'WARN' : 'OK';
            my $severity = $pct >= 95 ? 'CRITICAL' : $pct >= 90 ? 'HIGH' : $pct >= 80 ? 'WARN' : 'OK';
            report($level, "$label: $pct% used; available=".($label eq 'Space' ? sprintf('%.2f GiB', $free/1048576) : "$free inodes")." [$severity]");
        } else {
            report('UNKNOWN', "$label usage unavailable");
        }
    }
    my $fs = capture('df', '-PT', $root);
    report('INFO', $_) for split /\n/, ($fs // '');
    field('Package manager', $manager);
    return unless $manager eq 'APT';
    my @lists = glob('/var/lib/apt/lists/*_Packages*');
    my @times = sort {$b <=> $a} map {(stat($_))[9]} grep {-f $_} @lists;
    if (@times) {
        my $days = int((time - $times[0]) / 86400);
        $readiness{apt_age} = $days;
        report('INFO', 'Newest APT index: '.strftime('%Y-%m-%d %H:%M:%SZ', gmtime($times[0]))."; age=$days days");
    } else {
        report('INFO', 'APT package index age unavailable');
    }
}

sub audit_installation {
    if (-l '/spider') {
        my $dest=readlink('/spider');
        my $real=abs_path('/spider');
        report(!defined($real)||! -d '/spider'?'WARN':$real eq $root?'OK':'WARN', '/spider -> '.($dest//'unknown').' (resolved: '.($real//'unresolved').')');
    }
    elsif (-d '/spider') {
        report(abs_path('/spider') eq $root?'OK':'WARN','/spider is a physical directory');
    }
    else {
        report('WARN','/spider missing or not a directory');
    }
    heading('PATH COMPONENTS');
    my $p=$root;
    while (1) {
        my @s=stat($p);
        if (@s) {
            report('INFO',sprintf('%04o %s %s',$s[2]&07777,owner(@s[4,5]),$p));
        }
        else {
            report('ERROR',"Cannot stat $p: $!");
        }
        last if $p eq '/';
        $p =~ s{/[^/]+$}{};
        $p='/' if $p eq '';
    }
    heading('INSTALLATION STRUCTURE');
    for my $name (qw(perl perl/cluster.pl cmd data local local_cmd local_data filter .git)) {
        my $f="$root/$name";
        my $required=$name eq 'perl' || $name eq 'perl/cluster.pl' || $name eq 'cmd';
        my $valid=$name eq 'perl/cluster.pl' ? -f $f : $name eq '.git' ? -e $f : -d $f;
        $readiness{structure_missing}++ if $required && !$valid;
        report($valid?'OK':$required?'WARN':'INFO',"$name: ".($valid?'present':'missing or unexpected type'));
    }
}

# ----------------------------------------------------------------------------
# Running process candidates
# ----------------------------------------------------------------------------

sub audit_processes {
    heading('PROCESS CANDIDATES (Linux /proc; no command arguments printed)');
    if (opendir(my $dh,'/proc')) {
        my $found=0;
        for my $pid (grep {/^[0-9]+$/} readdir $dh) {
            open my $fh,'<',"/proc/$pid/cmdline" or next;
            local $/;
            my $raw=<$fh>;
            close $fh;
            next unless defined $raw;
            my @args=split /\0/,$raw;
            my $cwd=readlink("/proc/$pid/cwd");
            # DXSpider may rewrite its process title or run from the root directory.
            my $exe = readlink("/proc/$pid/exe");
            my $match=0;
            for my $arg (@args) {
                next unless $arg =~ m{(?:^|/)cluster\.pl$};
                my $candidate=File::Spec->file_name_is_absolute($arg)?$arg:defined($cwd)?"$cwd/$arg":next;
                my $resolved=abs_path($candidate);
                $match=1 if defined($resolved) && $resolved eq "$root/perl/cluster.pl";
            }
            if (!$match && defined($cwd) && ($cwd eq $root || $cwd eq "$root/perl")
                && defined($exe) && $exe =~ m{/perl[^/]*$}
                && $raw =~ /(?:^|[\s\/\x00])cluster\.pl(?:[\s\x00]|$)/) {
                $match = 1;
            }
            next unless $match;
            open my $st,'<',"/proc/$pid/status" or next;
            my $status=do {
                local $/;
                <$st>
            };
            close $st;
            my ($uid)=$status =~ /^Uid:\s+\d+\s+(\d+)/m;
            my ($gid)=$status =~ /^Gid:\s+\d+\s+(\d+)/m;
            next unless defined $uid && defined $gid;
            report('OK',"PID $pid effective owner ".owner($uid,$gid));
            my ($groups) = $status =~ /^Groups:[ \t]*(.*)$/m;
            my ($fsuid) = $status =~ /^Uid:\s+\d+\s+\d+\s+\d+\s+(\d+)/m;
            my ($fsgid) = $status =~ /^Gid:\s+\d+\s+\d+\s+\d+\s+(\d+)/m;
            push @process_owners, [$uid, $gid, $fsuid, $fsgid, [split /\s+/, ($groups // '')], $pid];
            if (open my $env, '<', "/proc/$pid/environ") {
                my $data = do { local $/; <$env> };
                close $env;
                my ($lib) = grep { /^PERL5LIB=/ } split /\0/, ($data // '');
                if (defined $lib) {
                    $lib =~ s/^PERL5LIB=//;
                    my @paths = split /:/, $lib;
                    report('INFO', "PID $pid PERL5LIB path: $_") for @paths;
                    push @process_inc, @paths;
                } else {
                    report('INFO', "PID $pid: PERL5LIB absent from visible initial environment");
                }
            } else {
                report('UNKNOWN', "PID $pid initial environment unavailable");
            }
            report('INFO', "PID $pid executable: ".($exe//'unknown'));
            my $details = capture('ps', '-p', $pid, '-o', 'lstart=', '-o', 'etimes=');
            report('INFO', "PID $pid start (UTC) / elapsed seconds: ".line($details));
            for my $key (qw(VmRSS VmSize Threads)) {
                my ($value) = $status =~ /^$key:\s*(.+)$/m;
                field("PID $pid $key", defined($value) && $value =~ /^(\d+)\s+kB$/ ? sprintf('%.2f MiB', $1/1024) : $value);
            }
            my $cpu = line(capture('ps','-p',$pid,'-o','pcpu='));
            $cpu =~ s/^\s+//;
            field("PID $pid CPU (lifetime)", $cpu =~ /^\d+(?:\.\d+)?$/ ? "$cpu%" : undef);
            my $limits = read_text("/proc/$pid/limits") // '';
            my ($soft,$hard) = $limits =~ /^Max open files\s+(\S+)\s+(\S+)/m;
            field('FD soft / hard limit', defined $soft ? "$soft / $hard" : undef);
            if (opendir my $fd, "/proc/$pid/fd") {
                my @fds = grep /^\d+$/, readdir $fd;
                closedir $fd;
                field('Open descriptors', defined($soft) && $soft =~ /^\d+$/ && $soft > 0 ? sprintf('%d / %d (%.2f%%)', scalar @fds, $soft, 100*@fds/$soft) : scalar @fds);
            }
            $found++;
        }
        closedir $dh;
        report('UNKNOWN','No matching visible process; rewritten titles or restricted /proc may hide the node') unless $found;
    }
    else {
        report('UNKNOWN','Process inspection unavailable');
    }
}

# ----------------------------------------------------------------------------
# Startup evidence (no service changes, no command arguments disclosed)
# ----------------------------------------------------------------------------

sub audit_startup {
    heading('STARTUP AND SERVICE MANAGEMENT');
    unless (@process_owners) {
        report('UNKNOWN', 'Live startup mechanism: no matching process');
    }
    for my $proc (@process_owners) {
        my $pid = $proc->[5];
        my $cg = capture('cat', "/proc/$pid/cgroup");
        my @units = defined($cg) ? ($cg =~ m{(?:^|/)([A-Za-z0-9_.\@:-]+\.service)(?=/|\s|$)}mg) : ();
        my $unit = @units ? $units[-1] : undef;
        my @parents;
        my %seen;
        my $current = $pid;
        while ($current > 0 && !$seen{$current}++ && @parents < 32) {
            my $status = capture('cat', "/proc/$current/status");
            last unless defined $status;
            my ($name) = $status =~ /^Name:\s*(.+)$/m;
            my ($ppid) = $status =~ /^PPid:\s*(\d+)/m;
            push @parents, "$current:" . ($name // '?');
            last unless defined $ppid;
            $current = $ppid;
        }
        report('INFO', "PID $pid ancestry: " . join(' <- ', @parents));
        if (defined $unit) {
            report('INFO', "PID $pid systemd cgroup unit: $unit (membership, not proof of launcher)");
            my $details = capture('systemctl', 'show', '--no-pager',
            '--property=Id,LoadState,ActiveState,UnitFileState,MainPID', '--', $unit);
            if (defined $details) {
                report('INFO', "Service $_") for grep { length } split /\n/, $details;
            } else {
                report('UNKNOWN', "Service properties unavailable for $unit");
            }
        }
        my $chain = join(' ', @parents);
        my @hints;
        push @hints, 'screen' if $chain =~ /:\s*screen\b/i;
        push @hints, 'tmux' if $chain =~ /:\s*tmux\b/i;
        push @hints, 'supervisor' if $chain =~ /:supervisord\b/i;
        push @hints, 'cron' if $chain =~ /:cron[d]?\b/i;
        push @hints, 'shell/session' if $chain =~ /:(?:bash|zsh|sh|sshd)\b/;
        push @hints, 'container cgroup' if defined($cg) && $cg =~ /docker|libpod|kubepods|containerd/;
        report('INFO', "PID $pid launcher hints: " . join(', ', @hints)) if @hints;
        if ($chain =~ /:(?:zsh|bash|sh)\b/ && $chain =~ /:sshd/) {
            $readiness{manual_start} = 1;
            report('INFO', "PID $pid launcher: SSH shell (inferred from ancestry)");
        } else {
            report('UNKNOWN', "PID $pid original launch method not conclusively established");
        }
    }
    my $found = 0;
    for my $dir ('/etc/systemd/system', '/usr/lib/systemd/system', '/lib/systemd/system', '/etc/init.d', '/etc/cron.d') {
        next unless -d $dir;
        unless (opendir(my $dh, $dir)) {
            report('UNKNOWN', "Cannot inspect $dir");
            next;
        } else {
            my @names = readdir $dh;
            closedir $dh;
            for my $name (sort @names) {
                next unless $name =~ /(?:dxspider|cluster\.pl|^spider(?:\.|$))/i;
                next unless -f "$dir/$name";
                report('INFO', "Startup configuration candidate: $dir/$name");
                if ($name =~ /\.service$/) {
                    my $details = capture('systemctl','show','--no-pager',
                    '--property=LoadState,ActiveState,UnitFileState,MainPID,User,Group,Restart,WorkingDirectory','--',$name);
                    if (defined $details) {
                        report('INFO', "$name $_") for split /\n/, $details;
                        $readiness{startup_failed} = 1 if $details =~ /^ActiveState=failed$/m;
                        report('WARN', "$name is in failed state") if $details =~ /^ActiveState=failed$/m;
                        my ($main) = $details =~ /^MainPID=(\d+)/m;
                        if (defined $main) {
                            my $match = grep { $_->[5] == $main } @process_owners;
                            report('INFO', "$name MainPID matches detected node: ".($match ? 'YES' : 'NO'));
                        }
                    } else { report('UNKNOWN', "Cannot query $name"); }
                }
                $found++;
            }
        }
    }
    report('INFO', 'No name-matched startup configuration found') unless $found;
    report('INFO', 'Automatic startup search limited: custom units, user services and crontabs may exist');
}

# ----------------------------------------------------------------------------
# Git and installed build
# ----------------------------------------------------------------------------

sub audit_git {
    heading('GIT AND INSTALLED BUILD');
    my $top=git('rev-parse','--show-toplevel');
    if (defined $top && line($top) eq $root) {
        for my $item (['Git version','--version'],['Branch','rev-parse','--abbrev-ref','HEAD'],['Commit','rev-parse','HEAD'],['Short commit','rev-parse','--short','HEAD'],['Commit date','show','-s','--format=%cI','HEAD'],['Upstream','rev-parse','--abbrev-ref','--symbolic-full-name','@{upstream}']) {
            my ($label,@args)=@$item;
            report('INFO',"$label: ".line(git(@args)));
        }
        $readiness{git_present} = 1;
        my $desc=line(git('describe','--long'));
        $readiness{build} = $desc;
        report('INFO',"DXSpider Git describe: $desc");
        if ($desc =~ /\A(.+)-(\d+)-g([0-9a-f]+)\z/) {
            report('INFO',"DXSpider version=$1 build=$2 revision=$3");
        }
        else {
            report('WARN','DXSpider version/build unavailable from git describe --long');
        }
        report('SKIP','Running build: not queried');
        my $status=git('status','--porcelain=v1','-z','--untracked-files=normal','--ignore-submodules=all');
        if (defined $status) {
            my ($tracked,$untracked,$backups)=(0,0,0);
            my @entries=split /\0/,$status;
            while (@entries) {
                my $e=shift @entries;
                if ($e =~ /^\?\? /) {
                    $untracked++;
                    $backups++ if $e =~ /(?:\.pre-|\.bak$|~$)/;
                    report('INFO', "Untracked: ".substr($e,3));
                }
                else {
                    $tracked++;
                    report('INFO', "Tracked change: $e");
                    if ($e =~ /^[RC]|^.[RC]/) {
                        report('INFO', "Previous path: ".(shift(@entries)//'unknown'));
                    }
                }
            }
            $readiness{git_changes} = $tracked + $untracked;
            $readiness{tracked} = $tracked;
            $readiness{untracked} = $untracked;
            report('INFO',"Tracked changes: $tracked; untracked entries: $untracked; backup-like names: $backups (submodules excluded)");
        }
        my $remotes=git('remote');
        for my $remote (split /\n/,($remotes//'')) {
            for my $kind ('fetch','push') {
                my @args=('remote','get-url','--all');
                push @args,'--push' if $kind eq 'push';
                my $urls=git(@args,'--',$remote);
                for my $url (split /\n/,($urls//'')) {
                    report('INFO',"Remote $remote $kind: ".redact_url($url));
                }
            }
        }
        my $divergence = line(git('rev-list','--left-right','--count','HEAD...@{upstream}'));
        if ($divergence =~ /^(\d+)\s+(\d+)$/) {
            report('INFO',"Ahead of cached upstream: $1");
            report('INFO',"Behind cached upstream: $2");
        } else {
            report('INFO','Cached upstream divergence unavailable');
        }
    }
    else {
        report('WARN','Git unavailable or installation is not its own Git worktree');
    }
}

# ----------------------------------------------------------------------------
# Dependency inventory
# ----------------------------------------------------------------------------

# ----------------------------------------------------------------------------
# Online dependency checks (isolated APT state and MetaCPAN)
# ----------------------------------------------------------------------------

sub online_enabled {
    return !$ENV{DXSPIDER_AUDIT_OFFLINE};
}

sub apt_snapshot {
    return unless online_enabled();
    my $dir = eval { tempdir('dxspider-audit-XXXXXXXX', DIR => '/var/tmp', CLEANUP => 1) };
    return unless defined $dir;
    chmod 0755, $dir or return;
    for my $part (qw(lists archives log empty.d)) {
        mkdir "$dir/$part", 0755 or return;
    }
    # Existing empty paths suppress missing-directory warnings on old and new APT.
    open my $empty, '>', "$dir/empty.conf" or return;
    close $empty or return;
    # Do not load host APT hooks or write host indexes/caches.
    my $config = "$dir/apt.conf";
    open my $fh, '>', $config or return;
    print {$fh} qq{Dir::Etc::parts "$dir/empty.d";
Dir::Etc::main "$dir/empty.conf";
Dir::State::lists "$dir/lists";
Dir::Cache::archives "$dir/archives";
Dir::Cache::pkgcache "";
Dir::Cache::srcpkgcache "";
Dir::State::extended_states "$dir/extended_states";
Dir::Log "$dir/log";
Acquire::Retries "0";
Acquire::http::Timeout "8";
Acquire::https::Timeout "8";
APT::Update::Error-Mode "any";
};
    close $fh or return;
    local $ENV{APT_CONFIG} = $config;
    my $errfile = "$dir/update.stderr";
    my $pid=open(my $pipe,'-|');
    return unless defined $pid;
    if (!$pid) {
        open STDIN,'<','/dev/null' or exit 125;
        open STDERR,'>',$errfile or exit 125;
        local $ENV{LC_ALL}='C';
        exec 'timeout','-k','5','120','apt-get','-q','update' or exit 127;
    }
    local $/;
    my $out=<$pipe>;
    return unless close $pipe;
    return unless defined $out && $out !~ /^(?:Err:|W:|E:)/m;
    return if -s $errfile; # Never treat a partial or warned refresh as complete.

    my @indexes = glob("$dir/lists/*_Packages*");
    return unless @indexes;
    return $config;
}

sub package_candidate {
    my ($package, $config) = @_;
    local $ENV{APT_CONFIG} = $config if defined $config;
    my $policy = capture('apt-cache', '-o', 'Dir::Cache::pkgcache=',
        '-o', 'Dir::Cache::srcpkgcache=', 'policy', $package);
    my ($candidate) = ($policy // '') =~ /^\s*Candidate:\s*(\S+)/m;
    return unless defined($candidate) && $candidate ne '(none)';
    my ($selected,$security,$repo)=(0,0,0);
    for my $row (split /\n/, $policy // '') {
        if ($row =~ /^\s*(?:\*\*\*\s+)?(\S+)\s+\d+\s*$/) { $selected=$1 eq $candidate; next; }
        if ($selected && $row =~ /^\s+\d+\s+\S+\s+\S+/) {
            $repo=1;
            $security=1 if $row =~ /^\s+\d+\s+\S+\s+(?:\S+-security\/|\S+\/updates\/)/;
        }
    }
    return unless $repo; # dpkg status alone is not repository availability
    return wantarray ? ($candidate,$security) : $candidate;
}

sub package_status {
    my ($installed, $available, $live) = @_;
    return 'NOT INSTALLED' unless defined $installed;
    return 'NOT DETERMINED' unless defined $available;
    return $live ? 'UP TO DATE' : 'MATCHES LOCAL INDEX' if $installed eq $available || defined capture('dpkg','--compare-versions',$installed,'eq',$available);
    return 'UPDATE AVAILABLE' . ($live ? '' : ' (LOCAL INDEX)')
        if defined capture('dpkg', '--compare-versions', $installed, 'lt', $available);
    return 'INSTALLED NEWER' if defined capture('dpkg', '--compare-versions', $installed, 'gt', $available);
    return 'NOT DETERMINED';
}

sub audit_packages {
    return audit_other_packages() unless $manager eq 'APT';
    my @packages = qw(perl git make gcc libtimedate-perl libnet-telnet-perl libcurses-perl libev-perl libjson-xs-perl libdata-structure-util-perl libmath-round-perl libnet-cidr-lite-perl procps cpanminus build-essential libmojolicious-perl libdbi-perl libdbd-sqlite3-perl libjson-perl libio-socket-ssl-perl);
    my %seen;
    my $arch = line(capture('dpkg', '--print-architecture'));
    @packages = grep { !$seen{$_}++ } map { my $p=$_; $p =~ s/:\Q$arch\E$//; $p } (@packages, sort keys %module_packages);
    heading('DEPENDENCY PACKAGE STATUS');
    unless (defined capture('dpkg-query', '--version')) {
        report('SKIP', 'Package update backend not implemented for this host');
        return;
    }
    my $config = apt_snapshot();
    my $source = defined $config ? 'LIVE' : 'LOCAL INDEX';
    $readiness{package_source} = $source;
    field('Package manager', 'APT');
    field('Version information', $source);
    $readiness{security_source}='APT candidate security-suite hint (positive findings only)' if $config || defined $readiness{apt_age};
    report('WARN', 'Local APT indexes are stale; online versions not verified') if !$config && ($readiness{apt_age} // 0) >= 14;
    field('Local index age', defined $readiness{apt_age} ? "$readiness{apt_age} days" : 'unavailable');
    report('INFO', 'Live APT uses configured sources and preferences with default APT settings; custom hooks and apt.conf settings are excluded.') if $config;
    report('INFO', online_enabled() ? 'Live repository refresh unavailable; local indexes used' : 'Online checks disabled') unless $config;
    printf "%-30s %-24s %-24s %s\n", 'Package', 'Installed', 'Available', 'Status';
    printf "%-30s %-24s %-24s %s\n", '-' x 30, '-' x 24, '-' x 24, '-' x 28;
    my %held = map { my $p=$_; $p =~ s/:\Q$arch\E$//; ($p => 1) } split /\n/, capture('apt-mark', 'showhold') // '';
    for my $pkg (@packages) {
        my $raw = capture('dpkg-query', '-W', '-f=${db:Status-Status}\t${Version}', $pkg);
        my ($installed) = ($raw // '') =~ /^installed\t(.+)$/;
        my ($available,$security) = package_candidate($pkg, $config);
        my $state = package_status($installed, $available, defined $config);
        $readiness{packages_checked}++;
        $readiness{package_updates}++ if $state =~ /^UPDATE AVAILABLE/;
        $readiness{package_matches}++ if $state eq 'UP TO DATE' || $state eq 'MATCHES LOCAL INDEX';
        if ($state =~ /^UPDATE AVAILABLE/) {
            push @opportunities, [$pkg, $installed, $available, 'APT', $held{$pkg} ? 'HELD: review hold first' : $config ? "apt-get install --only-upgrade $pkg" : 'Refresh indexes first'];
        }
        if ($state =~ /^UPDATE AVAILABLE/ && $security) { $state .= ' [SECURITY SUITE]'; $readiness{security_positive}++; }
        $readiness{packages_missing}++ unless defined $installed;
        $readiness{packages_unresolved}++ if $state eq 'NOT DETERMINED';
        printf "%-30s %-24s %-24s %s\n", $pkg, $installed // '-', $available // '-', $state . ($held{$pkg} ? ' [HELD]' : '');
    }
    report('UNKNOWN', 'One or more installed packages lack a verified repository candidate') if $readiness{packages_unresolved};
}

sub native_package_inventory {
    my ($kind) = @_;
    my $raw;
    if ($kind eq 'RPM' || $kind eq 'ZYPPER') {
        $raw = capture('rpm','-qa','--qf','%{NAME}.%{ARCH}\t%{EPOCHNUM}:%{VERSION}-%{RELEASE}\n');
    } elsif ($kind eq 'PACMAN') {
        $raw = capture('pacman','-Q');
    } elsif ($kind eq 'APK') {
        # Installed DB format: P=package, V=version; do not load or refresh repositories.
        $raw = read_text('/lib/apk/db/installed');
        return unless defined $raw;
        my %inventory;
        for my $block (split /\n\n+/, $raw) {
            my ($p) = $block =~ /^P:([\w.+-]+)$/m;
            my ($v) = $block =~ /^V:(\S+)$/m;
            push @{$inventory{$p}}, $v if defined $p && defined $v;
        }
        return \%inventory;
    } else { return; }
    return unless defined $raw;
    my %inventory;
    for (split /\n/, $raw) {
        next unless /^([\w.+-]+)\s+([\w.+:~^%=-]+)$/;
        push @{$inventory{$1}}, $2;
    }
    return \%inventory;
}

# Repository queries run without root privileges, with disposable caches and HOME.
# No package transaction, permanent cache refresh or key import is requested.
sub native_workspace {
    my $dir = eval { tempdir('dxspider-audit-native-XXXXXXXX', DIR=>'/var/tmp', CLEANUP=>1) };
    return unless defined $dir;
    my ($uid,$gid) = ($>, (split /\s+/, $))[0]);
    if ($> == 0) {
        my @n = getpwnam('nobody');
        return unless @n && $n[2] != 0 && $n[3] != 0;
        ($uid,$gid) = @n[2,3];
        mkdir "$dir/services",0700 or return;
        return unless chown $uid,$gid,"$dir/services";
        return unless chown $uid,$gid,$dir;
    } else { mkdir "$dir/services",0700 or return; }
    return [$dir,$uid,$gid];
}

sub native_query {
    my ($ws,$codes,@cmd) = @_;
    return unless $ws && command_available('timeout');
    my ($dir,$uid,$gid) = @$ws;
    my $pid = open(my $fh,'-|');
    return unless defined $pid;
    if (!$pid) {
        open STDIN,'<','/dev/null' or exit 125;
        open STDERR,'>','/dev/null' or exit 125;
        if ($> == 0) {
            $) = "$gid $gid";
            POSIX::setgid($gid) == 0 or exit 125;
            POSIX::setuid($uid) == 0 or exit 125;
            exit 125 if $> != $uid || $< != $uid || $> == 0;
        }
        chdir $dir or exit 125;
        open STDERR,'>',"$dir/query.stderr" or exit 125;
        $ENV{LC_ALL}='C'; $ENV{TZ}='UTC';
        $ENV{HOME}=$dir; $ENV{TMPDIR}=$dir;
        $ENV{XDG_CACHE_HOME}="$dir/cache";
        $ENV{XDG_CONFIG_HOME}="$dir/config";
        $ENV{XDG_DATA_HOME}="$dir/data";
        $ENV{XDG_STATE_HOME}="$dir/state-home";
        $ENV{CHECKUPDATES_DB}="$dir/pacman-db";
        exec 'timeout','-k','5','120',@cmd or exit 127;
    }
    local $/;
    my $raw=<$fh>;
    close $fh;
    my $status=$?;
    return if $status == -1 || ($status & 127);
    my $code=$status >> 8;
    return unless grep { $_ == $code } @$codes;
    return if -s "$dir/query.stderr";
    return ($raw // '',$code);
}

sub add_candidate {
    my ($out,$pkg,$ver) = @_;
    return unless defined $pkg && defined $ver && $pkg =~ /\A[\w.+-]+\z/ && $ver =~ /\A[\w.+:~^%=-]+\z/;
    # Ambiguous candidates must not be silently selected.
    $out->{$pkg} = exists $out->{$pkg} && $out->{$pkg} ne $ver ? 'AMBIGUOUS' : $ver;
}

sub parse_dnf_updates {
    my ($raw,$code,$json) = @_;
    my %out;
    if ($json) {
        return unless $has_json;
        my $obj=eval { JSON::PP::decode_json($raw) };
        return unless ref($obj) eq 'HASH';
        for my $section (keys %$obj) {
            next if $section =~ /obsolet/i;
            return unless ref($obj->{$section}) eq 'ARRAY';
            for my $p (@{$obj->{$section}}) {
                return unless ref($p) eq 'HASH' && defined $p->{name} && defined $p->{arch} && defined $p->{evr};
                add_candidate(\%out,"$p->{name}.$p->{arch}",$p->{evr});
            }
        }
    } else {
        for (split /\n/,$raw) {
            last if /^Obsoleting Packages/i;
            add_candidate(\%out,$1,$2) if /^\s*([\w.+-]+\.[\w]+)\s+([0-9][^\s]*)\s+\S+\s*$/;
        }
    }
    return if $code == 100 && !keys %out;
    return if $code == 0 && keys %out;
    return \%out;
}

sub dnf_updates {
    my ($ws,$security) = @_;
    my $dir=$ws->[0];
    my $cmd=command_available('dnf5')?'dnf5':command_available('dnf')?'dnf':command_available('yum')?'yum':undef;
    return unless defined $cmd;
    # A dnf executable can be a symlink to DNF5.
    my ($ver)=native_query($ws,[0],$cmd,'--version');
    $ver //= '';
    my $v5=$cmd eq 'dnf5' || $ver =~ /dnf5(?: version|\s)/i;
    my @opts=('--setopt=cachedir='.$dir.'/dnf-cache','--setopt=logdir='.$dir.'/logs','--setopt=*.skip_if_unavailable=False','--setopt=skip_if_unavailable=False');
    if ($v5) {
        push @opts,'--setopt=system_cachedir='.$dir.'/dnf-cache','--setopt=system_state_dir='.$dir.'/state','--setopt=transaction_history_dir='.$dir.'/history','--no-plugins';
    } else {
        push @opts,'--setopt=persistdir='.$dir.'/persist','--noplugins';
    }
    my @args=($cmd,'-q',@opts);
    push @args,'--refresh' if !$security && $cmd ne 'yum';
    push @args,'--security' if $security && !$v5;
    push @args, $v5?'check-upgrade':'check-update';
    push @args,'--security' if $security && $v5;
    push @args,'--json' if $v5;
    my ($raw,$code)=native_query($ws,[0,100],@args);
    my $result;
    if (defined $raw && $raw !~ /(?:no enabled repositories|no repositories available|failed to download|ignoring repositories|skipping repositories)/i) {
        $result=parse_dnf_updates($raw,$code,$v5);
    }
    # Older DNF5 releases do not support --json. Retry the same read-only query.
    if (!defined $result && $v5) {
        pop @args; # --json only
        ($raw,$code)=native_query($ws,[0,100],@args);
        if (defined $raw && $raw !~ /(?:no enabled repositories|no repositories available|failed to download|ignoring repositories|skipping repositories)/i) {
            $result=parse_dnf_updates($raw,$code,0);
        }
    }
    return $result;
}

sub parse_zypper_updates {
    my ($raw) = @_;
    my %out;
    my $header=0;
    for (split /\n/,$raw) {
        if (/\bName\s*\|\s*Current Version\s*\|\s*Available Version\s*\|\s*Arch/) { $header=1; next; }
        return if /(?:skipping repository|some of the repositories have not been refreshed|error)/i;
        next unless $header;
        my @c=map { my $v=$_; $v =~ s/^\s+|\s+$//g; $v } split /\|/;
        next unless @c==6;
        next if $c[2] eq 'Name';
        add_candidate(\%out,"$c[2].$c[5]",$c[4]);
    }
    return \%out if keys %out || $raw =~ /No updates found\./i;
    return;
}

sub zypper_updates {
    my ($ws)=@_;
    my $dir=$ws->[0];
    # Disable service refresh: service plugins and repository changes are outside scope.
    my @args=('zypper','--non-interactive','--no-color','--cache-dir',"$dir/zypp",'--servicesd-dir',"$dir/services");
    my ($raw)=native_query($ws,[0],@args,'refresh');
    return unless defined $raw && $raw !~ /(?:skipping repository|not been refreshed|error)/i;
    ($raw)=native_query($ws,[0],@args,'--no-refresh','list-updates');
    return unless defined $raw;
    my $out=parse_zypper_updates($raw);
    return unless defined $out;
    my ($patches,$code)=native_query($ws,[0,100,101],@args,'--no-refresh','patch-check');
    if (defined $patches) {
        $readiness{host_security_source}='Zypper patch-check (host-wide)';
        $readiness{host_security_status}=$code==101 ? 'SECURITY PATCHES AVAILABLE' : 'NO SECURITY PATCHES REPORTED';
        report('WARN','Zypper reports applicable host security patches; review vendor advisories') if $code==101;
    }
    return $out;
}

sub parse_pacman_updates {
    my ($raw,$code)=@_;
    my %out;
    for (split /\n/,$raw) {
        next unless /\S/;
        return unless /^([\w.+-]+)\s+\S+\s+->\s+(\S+)\s*$/;
        add_candidate(\%out,$1,$2);
    }
    return if ($code==2 && keys %out) || ($code==0 && !keys %out);
    return \%out;
}

sub parse_apk_versions {
    my ($raw,$inventory)=@_;
    my (%out,%ids);
    for my $name (keys %$inventory) {
        $ids{"$name-$_"}=$name for @{$inventory->{$name}};
    }
    for (split /\n/,$raw) {
        next if /^\s*(?:Installed\s+Available|$)/;
        next unless /^\s*(\S+)\s+([<>=?])\s*(\S*)\s*$/;
        my ($id,$cmp,$candidate)=($1,$2,$3);
        next unless exists $ids{$id};
        my $name=$ids{$id};
        if (exists $out{$name} && join(' ',@{$out{$name}}) ne "$cmp $candidate") { $out{$name}=['?','']; next; }
        next if $cmp ne '?' && (!length($candidate) || $candidate eq '?');
        $out{$name}=[$cmp,$candidate];
    }
    return keys %out ? \%out : undef;
}

sub native_repository_updates {
    my ($kind,$inventory)=@_;
    return unless online_enabled();
    my $ws=native_workspace() or return;
    if ($kind eq 'RPM') {
        my $out=dnf_updates($ws,0);
        if (defined $out) {
            my $sec=dnf_updates($ws,1);
            return ($out,$sec,'LIVE UPDATE LIST');
        }
    } elsif ($kind eq 'ZYPPER') {
        my $out=zypper_updates($ws);
        return ($out,undef,'LIVE UPDATE LIST') if defined $out;
    } elsif ($kind eq 'PACMAN' && command_available('checkupdates')) {
        # A fresh workspace needs an actual sync, never use a host DB refresh.
        my ($raw,$code)=native_query($ws,[0,2],'checkupdates');
        my $out=defined $raw ? parse_pacman_updates($raw,$code) : undef;
        return ($out,undef,'LIVE UPDATE LIST') if defined $out;
    } elsif ($kind eq 'APK') {
        my ($raw)=native_query($ws,[0],'apk','--no-cache','version');
        my $out=defined $raw ? parse_apk_versions($raw,$inventory) : undef;
        return ($out,undef,'LIVE') if defined $out;
    }
    return;
}
# Positive security-fix hints only. Compare versions using the native comparator,
# never Perl's version ordering. Do not send installed package names to feeds.
sub native_version_cmp {
    my ($kind,$a,$b)=@_;
    return unless defined $a && defined $b && $a =~ /\A[\w.+:~^%=-]+\z/ && $b =~ /\A[\w.+:~^%=-]+\z/;
    return if $a =~ /^-/ || $b =~ /^-/;
    my $raw = $kind eq 'PACMAN' ? capture('vercmp',$a,$b) : $kind eq 'APK' ? capture('apk','--no-network','version','-t',$a,$b) : undef;
    return unless defined $raw;
    return $1 <=> 0 if $kind eq 'PACMAN' && $raw =~ /\A(-?\d+)\s*\z/;
    return $raw =~ /^</ ? -1 : $raw =~ /^>/ ? 1 : 0 if $kind eq 'APK' && $raw =~ /\A[<>=]\s*\z/;
    return;
}

sub security_fix_between {
    my ($kind,$installed,$fixed,$candidate)=@_;
    my $lo=native_version_cmp($kind,$installed,$fixed);
    my $hi=native_version_cmp($kind,$candidate,$fixed);
    return defined($lo) && defined($hi) && $lo < 0 && $hi >= 0;
}

sub arch_security_hints {
    my ($data,$inventory,$candidates)=@_;
    return unless ref($data) eq 'ARRAY' && @$data;
    my %hints;
    for my $r (@$data) {
        next unless ref($r) eq 'HASH' && ref($r->{packages}) eq 'ARRAY' && defined $r->{fixed} && !ref($r->{fixed});
        for my $p (@{$r->{packages}}) {
            next if ref($p) || !defined($p) || !exists $candidates->{$p} || exists $hints{$p};
            next unless ref($inventory->{$p}) eq 'ARRAY' && @{$inventory->{$p}} == 1;
            next unless defined $r->{affected} && !ref($r->{affected});
            my $affected=native_version_cmp('PACMAN',$inventory->{$p}[0],$r->{affected});
            next unless defined $affected && $affected >= 0;
            $hints{$p}=$r->{fixed} if security_fix_between('PACMAN',$inventory->{$p}[0],$r->{fixed},$candidates->{$p});
        }
    }
    return \%hints;
}

sub apk_origins {
    my ($raw)=@_;
    my %origins;
    for my $block (split /\n\n+/, $raw // '') {
        my ($p)=$block =~ /^P:([\w.+-]+)$/m;
        my ($o)=$block =~ /^o:([\w.+-]+)$/m;
        $origins{$p}=$o if defined $p && defined $o;
    }
    return \%origins;
}

sub alpine_security_hints {
    my ($data,$inventory,$candidates,$origins)=@_;
    return unless ref($data) eq 'HASH' && ref($data->{packages}) eq 'ARRAY';
    my %fixes;
    for my $row (@{$data->{packages}}) {
        next unless ref($row) eq 'HASH' && ref($row->{pkg}) eq 'HASH';
        my $p=$row->{pkg};
        next unless defined $p->{name} && !ref($p->{name}) && ref($p->{secfixes}) eq 'HASH';
        $fixes{$p->{name}}=$p->{secfixes};
    }
    return unless keys %fixes;
    my %hints;
    for my $pkg (keys %$candidates) {
        my $origin=$origins->{$pkg};
        next unless defined $origin && exists $fixes{$origin};
        next unless ref($inventory->{$pkg}) eq 'ARRAY' && @{$inventory->{$pkg}} == 1;
        for my $fixed (sort keys %{$fixes{$origin}}) {
            my $ids=$fixes{$origin}{$fixed};
            next unless ref($ids) eq 'ARRAY' && grep { defined($_) && !ref($_) && /^CVE-\d{4}-\d+/ } @$ids;
            if (security_fix_between('APK',$inventory->{$pkg}[0],$fixed,$candidates->{$pkg})) {
                $hints{$pkg}=$fixed; last;
            }
        }
    }
    return \%hints;
}

sub fetch_security_json {
    my ($url)=@_;
    return unless online_enabled() && $has_json && command_available('curl');
    my $raw=capture('curl','-q','--fail','--silent','--location','--proto','=https','--proto-redir','=https','--connect-timeout','4','--max-time','15','--max-filesize','12000000',$url);
    return unless defined $raw && length($raw) <= 12000000;
    return eval { JSON::PP::decode_json($raw) };
}

sub native_security_hints {
    my ($kind,$inventory,$updates,$wanted)=@_;
    return unless online_enabled() && defined $updates;
    my %candidates;
    for my $p (keys %$wanted) {
        next unless exists $updates->{$p};
        if ($kind eq 'APK') {
            my $r=$updates->{$p};
            $candidates{$p}=$r->[1] if ref($r) eq 'ARRAY' && $r->[0] eq '<' && length($r->[1]);
        } elsif ($kind eq 'PACMAN') {
            $candidates{$p}=$updates->{$p} unless $updates->{$p} eq 'AMBIGUOUS';
        }
    }
    # Do not apply Arch advisories to Manjaro or other derivatives.
    if ($kind eq 'PACMAN' && ($os_release{ID}//'') eq 'arch' && command_available('vercmp')) {
        my $url='https://security.archlinux.org/issues/all.json';
        my $hints=arch_security_hints(fetch_security_json($url),$inventory,\%candidates);
        $readiness{security_source}='Arch Security Tracker; candidate fix hints only' if defined $hints;
        return $hints;
    }
    if ($kind eq 'APK' && ($os_release{ID}//'') eq 'alpine') {
        my ($branch)=($os_release{VERSION_ID}//'') =~ /\A(\d+\.\d+)(?:\.\d+)?\z/;
        return unless defined $branch;
        my $origins=apk_origins(read_text('/lib/apk/db/installed'));
        my (%all,$success);
        for my $repo (qw(main community)) {
            my $data=fetch_security_json("https://secdb.alpinelinux.org/v$branch/$repo.json");
            my $hints=alpine_security_hints($data,$inventory,\%candidates,$origins);
            next unless defined $hints;
            $success++;
            %all=(%all,%$hints);
        }
        return unless $success;
        $readiness{security_source}="Alpine SecDB v$branch ($success/2 feeds); candidate fix hints only";
        return \%all;
    }
    return;
}

sub audit_other_packages {
    heading('DEPENDENCY PACKAGE STATUS');
    field('Package manager', $manager eq 'RPM' ? (command_available('dnf5') ? 'DNF5 / RPM' : command_available('dnf') ? 'DNF / RPM' : command_available('yum') ? 'YUM / RPM' : 'RPM') : $manager);
    my $inventory = native_package_inventory($manager);
    unless (defined $inventory && keys %$inventory) {
        $readiness{package_source} = 'UNAVAILABLE';
        report('UNKNOWN', 'Native package inventory unavailable or unsupported');
        return;
    }
    my ($updates,$security,$source)=native_repository_updates($manager,$inventory);
    my $pacman = $manager eq 'PACMAN' && command_available('vercmp');
    $source //= $pacman ? 'LOCAL INDEX' : 'INSTALLED ONLY';
    $readiness{package_source} = $source;
    field('Version information', $source);
    report('INFO', 'Native online query: unprivileged, isolated cache, plugins/services excluded where applicable; entitlement and exclusions may differ from normal administration.') if defined $updates;
    report('INFO', 'Online query unavailable or disabled; no live update claim.') unless defined $updates;
    report('INFO', 'Pacman online check requires an existing checkupdates utility; no tool installation attempted.') if $manager eq 'PACMAN' && online_enabled() && !command_available('checkupdates');
    if (defined $security) { $readiness{security_source}='DNF advisory filter (positive findings only)'; }
    my @tools = qw(perl perl-interpreter perl-libs git make gcc cpanminus perl-App-cpanminus perl-app-cpanminus procps procps-ng);
    my %wanted = %module_packages;
    for my $pkg (keys %$inventory) {
        $wanted{$pkg} = 1 if grep { $pkg eq $_ || (($manager eq 'RPM' || $manager eq 'ZYPPER') && $pkg =~ /^\Q$_\E\.[\w]+$/) } @tools;
    }
    if ($manager eq 'PACMAN' || $manager eq 'APK') {
        $security=native_security_hints($manager,$inventory,$updates,\%wanted);
    }
    report('UNKNOWN','No dependency packages identified in native inventory') unless keys %wanted;
    printf "%-36s %-32s %-24s %s\n", 'Package','Installed','Available','Status';
    print join(' ',map {'-' x $_} (36,32,24,24)),"\n";
    for my $pkg (sort keys %wanted) {
        my $versions = $inventory->{$pkg};
        $readiness{packages_checked}++;
        my ($candidate, $status) = (undef, 'NOT DETERMINED');
        if (!$versions || !@$versions) { $status='NOT INSTALLED'; $readiness{packages_missing}++; }
        elsif (@$versions != 1) { $status='MULTIPLE INSTALLED VERSIONS'; }
        elsif (defined $updates && $manager eq 'APK') {
            if (ref($updates->{$pkg}) eq 'ARRAY') {
                my ($cmp,$v)=@{$updates->{$pkg}};
                $candidate=$v if length $v && $v ne '?';
                $status=$cmp eq '<' && defined $candidate ? 'UPDATE AVAILABLE' : $cmp eq '=' ? 'UP TO DATE' : $cmp eq '>' ? 'INSTALLED NEWER' : 'NOT DETERMINED';
            }
        } elsif (defined $updates) {
            $candidate=$updates->{$pkg};
            if (defined $candidate) { $status=$candidate eq 'AMBIGUOUS' ? 'NOT DETERMINED' : 'UPDATE AVAILABLE'; }
            else { $status='NO UPDATE LISTED'; }
        } elsif ($pacman) {
            my $info = capture('pacman','-Si','--',$pkg);
            ($candidate) = ($info // '') =~ /^Version\s*:\s*(\S+)\s*$/m;
            my $cmp = defined $candidate ? capture('vercmp',$versions->[0],$candidate) : undef;
            if (defined $cmp && $cmp =~ /^(-?\d+)\s*$/) {
                $status = $1 < 0 ? 'UPDATE AVAILABLE (LOCAL INDEX)' : $1 > 0 ? 'INSTALLED NEWER' : 'MATCHES LOCAL INDEX';
            }
        }
        if ($status =~ /^UPDATE/) {
            $readiness{package_updates}++;
            my $action=$manager eq 'PACMAN' ? 'Review full system upgrade; avoid partial upgrades' : 'Review native package manager update';
            if (defined $security && exists $security->{$pkg} && $security->{$pkg} ne 'AMBIGUOUS') {
                $status .= $manager =~ /^(?:PACMAN|APK)$/ ? ' [SECURITY FIX HINT]' : ' [SECURITY ADVISORY]'; $readiness{security_positive}++; $action=$manager eq 'PACMAN' ? 'Review security advisory; full system upgrade only' : 'Review security advisory and native update';
            }
            push @opportunities, [$pkg,$versions->[0],$candidate,$manager,$action];
        }
        $readiness{package_matches}++ if $status eq 'UP TO DATE' || $status eq 'MATCHES LOCAL INDEX';
        $readiness{packages_no_update_listed}++ if $status eq 'NO UPDATE LISTED';
        $readiness{packages_unresolved}++ if $status =~ /^(?:NOT DETERMINED|MULTIPLE)/;
        printf "%-36s %-32s %-24s %s\n", safe($pkg), $versions ? safe(join(', ',@$versions)) : '-', safe($candidate // '-'), $status;
    }
    if ($source eq 'LOCAL INDEX') { report('INFO', 'Pacman candidates from existing local sync databases only; no refresh performed'); }
    elsif ($source eq 'INSTALLED ONLY') { report('UNKNOWN', 'Repository candidate checks unavailable; installed packages inventoried only'); }
    print "NO UPDATE LISTED does not establish that a package exists in a repository or is fully patched.\n" if $source eq 'LIVE UPDATE LIST';
    report('UNKNOWN', 'One or more native package versions could not be compared') if $readiness{packages_unresolved};
    print "No distro-specific required-package baseline inferred; Perl modules are checked separately.\n";
}

sub cpan_latest {
    my ($module) = @_;
    return unless online_enabled() && $has_json;
    my $raw = capture('curl', '-q', '--fail', '--silent', '--connect-timeout', '3',
        '--max-time', '5', "https://fastapi.metacpan.org/v1/module/$module");
    return unless defined $raw;
    my $data = eval { JSON::PP::decode_json($raw) };
    return unless ref($data) eq 'HASH';
    my $v = $data->{version};
    return defined($v) && !ref($v) && $v =~ /^v?[0-9][0-9._]*$/ ? $v : undef;
}

sub module_origin {
    my ($module, $path) = @_;
    return ('UNKNOWN', '-') unless defined $path;
    my ($raw, $pkg);
    if ($manager eq 'APT') {
        $raw = capture('dpkg-query', '-S', $path);
        ($pkg) = ($raw // '') =~ /^([a-z0-9][a-z0-9+.-]*(?::[a-z0-9-]+)?): /m;
    } elsif ($manager eq 'RPM' || $manager eq 'ZYPPER') {
        $raw = capture('rpm','-qf','--qf','%{NAME}.%{ARCH}\n',$path);
        ($pkg) = ($raw // '') =~ /\A([\w.+-]+)\n?\z/;
    } elsif ($manager eq 'PACMAN') {
        $raw = capture('pacman','-Qqo','--',$path);
        ($pkg) = ($raw // '') =~ /\A([\w.+-]+)\n?\z/;
    } elsif ($manager eq 'APK') {
        $raw = capture('apk','--no-network','info','--who-owns',$path);
        if (($raw // '') =~ / is owned by ([\w.+-]+)\s*$/) {
            my $owner_id = $1;
            my $inv = native_package_inventory('APK');
            my @matches = grep { my $name = $_; grep { "$name-$_" eq $owner_id } @{$inv->{$name}} } keys %{ $inv // {} };
            $pkg = $matches[0] if @matches == 1;
        }
    }
    return ($manager, $pkg) if defined $pkg;
    require Config;
    for my $key (qw(sitelibexp sitearchexp)) {
        my $dir = $Config::Config{$key};
        return ('SITE', '-') if defined $dir && index($path, "$dir/") == 0;
    }
    return ('UNKNOWN', '-');
}

sub audit_cpan_version {
    my ($module, $installed, $origin, $pkg, $type, $present) = @_;
    # Missing modules are an inventory finding, not a failed online comparison.
    my $latest = $present && defined $installed ? cpan_latest($module) : undef;
    my $comparison;
    $comparison = eval { version->parse("$installed") <=> version->parse($latest) }
        if defined $installed && defined $latest;
    my $state = !$present ? 'NOT INSTALLED' : !defined $installed ? 'VERSION UNKNOWN' : !online_enabled() ? 'OFFLINE' : !defined $comparison ? 'NOT DETERMINED' : $comparison < 0 ? 'NEWER RELEASE' : $comparison > 0 ? 'INSTALLED NEWER' : 'UP TO DATE';
    $readiness{cpan_checked}++ if defined $comparison;
    $readiness{cpan_unresolved}++ if online_enabled() && $present && !defined $comparison;
    $readiness{module_version_unknown}++ if $present && !defined $installed;
    $readiness{cpan_matches}++ if $state eq 'UP TO DATE';
    $readiness{cpan_newer_installed}++ if $state eq 'INSTALLED NEWER';
    if ($state eq 'NEWER RELEASE') {
        $readiness{cpan_updates}++;
        $readiness{"newer_$origin"}++;
        $readiness{newer_core}++ if $type eq 'CORE';
        my $action = $type eq 'CORE' ? 'Review Perl/core compatibility' : $origin eq 'SITE' ? "cpanm $module (review first)" : $origin =~ /^(?:APT|RPM|ZYPPER|PACMAN|APK)$/ ? "$origin preferred; CPAN override requires review" : 'Verify installation origin first';
        push @opportunities, [$module, "$installed", $latest, "$origin/$type", $action];
    }
    printf "%-23s %-9s %-10s %-13s %-13s %s\n", $module, $type, $origin, $installed // '-', $latest // '-', $state;
}

sub audit_dependencies {
    report('INFO', "Audit Perl: $^V ($^X)");
    my %required = map { $_ => 1 } qw(EV Mojolicious DBI DBD::SQLite JSON JSON::XS Data::Structure::Util Math::Round Net::CIDR::Lite);
    heading('PERL MODULES (static discovery)');
    report('INFO', 'Installation tools: compiler, make, cpanminus (not asserted as runtime requirements)');
    report('INFO', 'Other module requirements are historical baseline, not branch-certified');
    report('INFO', "Process initial library path (not complete runtime INC): $_") for @process_inc;
    unless (eval { require Module::Metadata; require Module::CoreList; 1 }) {
        report('UNKNOWN','Core metadata modules unavailable in this Perl installation; static module discovery skipped');
        audit_packages();
        return;
    }
    my (@copies, @missing_required);
    $readiness{module_inventory_complete} = 1;
    printf "%-23s %-9s %-10s %-13s %-13s %s\n", 'Module', 'Type', 'Managed by', 'Installed', 'Latest CPAN', 'Status';
    print join(' ', map { '-' x $_ } (23,9,10,13,13,20)), "\n";
    for my $module (qw(Data::Dumper Date::Parse Net::Telnet Curses Time::HiRes Digest::SHA DB_File EV Mojolicious DBI DBD::SQLite JSON JSON::XS Data::Structure::Util Math::Round Net::CIDR::Lite IO::Socket::SSL)) {
        my $is_core = eval { Module::CoreList::is_core($module, undef, $]) };
        my $type = $@ ? 'UNKNOWN' : $is_core ? 'CORE' : 'EXTERNAL';
        my $version;
        my $relative = $module;
        $relative =~ s{::}{/}g;
        $relative .= '.pm';
        my %seen;
        my $priority = 0;
        my ($origin, $pkg) = ('UNKNOWN', '-');
        for my $dir (@INC) {
            next if ref $dir;
            my $path = abs_path(File::Spec->catfile($dir, $relative));
            next unless defined $path && -f $path && !$seen{$path}++;
            my $copy = eval { Module::Metadata->new_from_file($path) };
            my $v = $copy ? eval { $copy->version($module) } : undef;
            my ($copy_origin, $copy_pkg) = module_origin($module, $path);
            $module_packages{$copy_pkg} = 1 if $copy_origin =~ /^(?:APT|RPM|ZYPPER|PACMAN|APK)$/;
            unless ($priority) {
                ($origin, $pkg) = ($copy_origin, $copy_pkg);
                $version = $v;
            }
            push @copies, [$module, $priority++ ? 'ALTERNATIVE' : 'FIRST', $copy_origin, $copy_pkg, $v // '-', $path];
        }
        $readiness{modules_found}++ if $priority;
        $readiness{modules_missing}++ unless $priority;
        push @missing_required, $module if !$priority && $required{$module};
        audit_cpan_version($module, $version, $origin, $pkg, $type, $priority > 0);
    }
    report('WARN', "Required baseline module $_ not found") for @missing_required;
    heading('PERL MODULE FILES AND OWNERSHIP');
    print "SITE = unmanaged Perl site path; CPAN/CPANM/manual installer not proven.\n";
    printf "%-23s %-11s %-9s %-25s %-12s %s\n", qw(Module Priority Manager Package Version Path);
    print join(' ', map { '-' x $_ } (23,11,9,25,12,40)), "\n";
    for my $copy (@copies) {
        printf "%-23s %-11s %-9s %-25s %-12s %s\n", map { safe($_) } @$copy;
    }
    report('SKIP', 'Module loadability not tested: loading arbitrary installed code is not guaranteed read-only.');
    report('INFO', 'Current branch requirements and minimum versions not verified; inventory is a historical baseline.');
    audit_packages();
    report('UNKNOWN', 'One or more online CPAN comparisons could not be completed') if online_enabled() && $readiness{cpan_unresolved};
    report('WARN', 'Security-related package update hints identified: '.$readiness{security_positive}.' ('.($readiness{package_source}//'unknown source').'); review vendor advisories') if $readiness{security_positive};
    report('INFO', 'Package candidates follow repository policy where supported; MetaCPAN releases are not compatibility recommendations. DB_File can be supplied by Perl itself.');

}

# ----------------------------------------------------------------------------
# Filesystem permissions and ownership
# ----------------------------------------------------------------------------

sub audit_filesystem {
    heading('OWNERSHIP AND PERMISSIONS AUDIT');
    my $rootdev=(stat($root))[0];
    {
        local $SIG{__WARN__}=sub {
            report('ERROR', $_[0]);
        };
        find({
            no_chdir => 1,
            follow => 0,
            wanted => sub {
                my $f=$File::Find::name;
                my @s=lstat($f);
                unless (@s) {
                    report('ERROR',"Cannot lstat $f: $!");
                    return;
                }
                my $m=$s[2];
                my $rel=File::Spec->abs2rel($f,$root);
                my $type=S_ISLNK($m)?'link':S_ISDIR($m)?'dir':S_ISREG($m)?'file':'other';
                $total++;
                $owners{"$s[4]:$s[5]"}++;
                $modes{sprintf('%s %04o',$type,$m&07777)}++;
                if ($type eq 'link') {
                    my $target=readlink($f);
                    my $real=abs_path($f);
                    report('INFO', "Link $rel -> ".($target//'unknown')." (resolved: ".($real//'unresolved').")");
                    report('WARN',"Unresolved link $rel") unless defined($real) && -e $f;
                    report('INFO',"External link $rel -> ".($target//'unknown')) if defined($real) && $real ne $root && index($real,"$root/")!=0;
                    return;
                }
                if ($type eq 'dir' && $s[0]!=$rootdev) {
                    $File::Find::prune=1;
                    report('INFO',"Other filesystem not traversed: $rel");
                    return;
                }
                for my $proc (@process_owners) {
                    my ($uid,$gid,$fu,$fg,$groups,$pid) = @$proc;
                    next unless defined $fu && defined $fg;
                    my $bits = $fu == $s[4] ? ($m >> 6) & 7 : ($fg == $s[5] || grep { $_ eq $s[5] } @$groups) ? ($m >> 3) & 7 : $m & 7;
                    my $need = $type eq 'dir' ? ($rel =~ m{^(?:local_data|filter)(?:/|$)} ? 7 : 5) : $type eq 'file' ? ($rel =~ m{^(?:local_data|filter)/.*(?:\.db|\.sqlite3?|\.dat|\.db-wal|\.db-shm)$}i ? 6 : 4) : 0;
                    next if $fu == 0; # root access cannot be inferred from mode bits alone
                    report('WARN', "PID $pid mode-bit access potentially insufficient: $rel") if ($bits & $need) != $need;
                }
                if ($type eq 'file' && $rel =~ m{(?:^|/)(?:users\.v[0-9]+(?:\.db)?|registration\.json|[^/]+\.key)$}i && ($m & 0004)) {
                    report('WARN', "Potentially sensitive file readable by others: $rel");
                }
                report('WARN',sprintf('World writable %s %04o %s',$type,$m&07777,$rel)) if $m&0002;
                if ($type eq 'dir' && ($m & 0777) == 0774) {
                    report('INFO', sprintf('Non-0755 directory %04o %s', $m & 07777, $rel));
                }
                if (@process_owners && !grep {$_->[0] == $s[4]} @process_owners) {
                    report('INFO', "Owner differs from process UID: $rel (".owner(@s[4,5]).")");
                }
                report('INFO',sprintf('Special mode %04o %s',$m&07777,$rel)) if $m&07000;
                report('WARN',"Directory has no execute bits: $rel") if $type eq 'dir' && !($m&0111);
                report('WARN',"Unreadable by audit user: $rel") if ($type eq 'dir' || $type eq 'file') && !-r $f;
                report('WARN',"Directory not searchable by audit user: $rel") if $type eq 'dir' && !-x $f;
            },
        }, $root);
    }
}

# ----------------------------------------------------------------------------
# Listening sockets
# ----------------------------------------------------------------------------

# ----------------------------------------------------------------------------
# Optional DXWeb services (host inventory, no service changes)
# ----------------------------------------------------------------------------

sub audit_web_services {
    heading('DXWEB AND DXWEB ADMIN');
    my %processes;
    my $proc_visible = opendir(my $dh, '/proc');
    if ($proc_visible) {
        for my $pid (grep { /^\d+$/ } readdir $dh) {
            my $raw = read_text("/proc/$pid/cmdline");
            next unless defined $raw;
            for my $arg (split /\0/, $raw) {
                my ($name) = $arg =~ m{(?:^|/)(dxweb(?:-admin)?)(?:\.pl)?$}i;
                next unless defined $name;
                push @{$processes{lc $name}}, $pid;
                last;
            }
        }
        closedir $dh;
    }
    for my $name (qw(dxweb dxweb-admin)) {
        my $unit = "$name.service";
        my @paths = grep { -f $_ } map { "$_/$unit" }
            qw(/etc/systemd/system /run/systemd/system /usr/lib/systemd/system /lib/systemd/system);
        my $details = capture('systemctl', 'show', '--no-pager',
            '--property=LoadState,ActiveState,SubState,UnitFileState,MainPID,User,Group,Restart,WorkingDirectory,FragmentPath,DropInPaths', '--', $unit);
        my %props = map { split /=/, $_, 2 } grep { /=/ } split /\n/, ($details // '');
        my %pids = map { $_ => 1 } @{$processes{$name} // []};
        $pids{$props{MainPID}} = 1 if ($props{MainPID} // 0) > 0 && -d "/proc/$props{MainPID}";
        print "\n$unit\n", "-" x 64, "\n";
        field("Status", keys %pids ? 'RUNNING (host candidate)' : !$proc_visible || $> != 0 ? 'UNKNOWN' : 'NOT DETECTED');
        field("Service file", $_) for @paths;
        for my $key (sort keys %props) {
            field($key, length($props{$key}) ? $props{$key} : '-');
        }
        for my $pid (sort {$a <=> $b} keys %pids) {
            my $cwd = readlink("/proc/$pid/cwd") // '';
            my $associated = $cwd eq $root || index($cwd, "$root/") == 0;
            $web_pids{$pid} = $name if $associated;
            field("PID $pid association", $associated ? 'cwd under audited root' : 'not established');
        }
        report('WARN', "$unit is in failed state") if ($props{ActiveState} // '') eq 'failed';
        report('INFO', "$unit service status unavailable") unless defined $details;
        report('INFO', "$name optional component; absence is not an update blocker") unless keys %pids;
        $readiness{"web_$name"} = grep({ $_ eq $name } values %web_pids) ? 'RUNNING (associated)' : keys %pids ? 'RUNNING (host candidate)' : !$proc_visible || $> != 0 ? 'UNKNOWN' : 'NOT DETECTED';
    }
}

sub audit_sockets {
    heading('LISTENING SOCKETS (local inventory)');
    my $out = capture('ss','-H','-lntu','-p');
    if (defined $out) {
        $readiness{sockets_seen} = 1;
        printf "%-15s %-5s %-7s %-8s %-8s %-45s %-24s %s\n", qw(Component Proto State Recv-Q Send-Q Local Peer Processes);
        print join(' ', map { '-' x $_ } (15,5,7,8,8,45,24,30)), "\n";
        for my $line (split /\n/, $out) {
            my @pids = $line =~ /pid=(\d+)/g;
            my $match = grep { my $p = $_; grep { $_->[5] == $p } @process_owners } @pids;
            $readiness{node_sockets}++ if $match;
            my %web = map { $web_pids{$_} => 1 } grep { exists $web_pids{$_} } @pids;
            my $component = $match ? 'DXSpider' : keys %web ? join('/', sort keys %web) : 'Host';
            my $clean=$line; $clean =~ s/^\s+|\s+$//g;
            my @parts = split /\s+/, $clean, 7;
            if (@parts >= 6) {
                printf "%-15s %-5s %-7s %-8s %-8s %-45s %-24s %s\n", map { safe($_) } ($component, @parts[0..5], $parts[6] // '-');
                report('INFO', $line, 1);
            } else { report('INFO', $line); }
        }
        report('INFO','Expected ports and conflicts not verified against runtime configuration');
    } else {
        report('UNKNOWN','Socket inventory unavailable');
    }
}

# ----------------------------------------------------------------------------
# Database metadata
# ----------------------------------------------------------------------------

sub database_candidates {
    my ($configured, $discovered) = @_;
    my (%main, %aux, %seen);
    for my $path (@$configured, @$discovered) {
        if ($path =~ /-(?:wal|shm|journal)$/i) { $aux{$path} = 1; }
        else { $main{$path} = 1; }
    }
    my @rows;
    for my $db (grep { $main{$_} && !$seen{$_}++ } @$configured, sort keys %main) {
        push @rows, [$db, 'MAIN'];
        for my $suffix (qw(wal shm journal)) {
            my $p = "$db-$suffix";
            push @rows, [$p, -f $db ? 'AUX' : 'ORPHAN'] if ($aux{$p} || -e $p || -l $p) && !$seen{$p}++;
        }
    }
    for my $p (sort keys %aux) {
        next if $seen{$p}++;
        (my $base = $p) =~ s/-(?:wal|shm|journal)$//i;
        push @rows, [$p, -f $base ? 'AUX' : 'ORPHAN'];
    }
    return @rows;
}

sub audit_databases {
    heading('DATABASE FILES (metadata only)');
    my @discovered;
    if (opendir my $dh, "$root/local_data") {
        @discovered = map { "$root/local_data/$_" } sort grep { /\.(?:db|sqlite3?)(?:-(?:wal|shm|journal))?$/i } readdir $dh;
        closedir $dh;
    } elsif (-d "$root/local_data") {
        report('UNKNOWN', 'Cannot enumerate local_data database candidates');
        $readiness{db_inventory_incomplete} = 1;
    }
    my @rows = database_candidates(\@database_paths, \@discovered);
    my $width = 55;
    for my $row (@rows) { my $n = length safe($row->[0]); $width = $n if $n > $width; }
    printf "%-*s %12s %-5s %-7s %s\n", $width, qw(File Size Mode Type Owner);
    print join(" ", map { "-" x $_ } ($width,12,5,7,24)), "\n";
    my %main_seen;
    my @warnings;
    for my $row (@rows) {
        my ($path, $kind) = @$row;
        my @st = stat($path);
        if (@st && -f _) {
            # Count physical database files once, even through symlinks/hardlinks.
            if ($kind eq "MAIN") {
                if ($main_seen{"$st[0]:$st[1]"}++) { $kind = "ALIAS"; }
                else { $readiness{db_found}++; }
            } else { $readiness{db_aux}++; }
            printf "%-*s %12s %04o  %-7s %s\n", $width, safe($path), sprintf("%.2f MiB",$st[7]/1048576), $st[2]&07777, $kind, safe(owner(@st[4,5]));
            report('INFO', $path, 1);
            if ($kind eq 'ORPHAN') {
                $readiness{db_orphan}++;
                push @warnings, "SQLite auxiliary file without visible main database: $path";
            }
        } elsif ($kind eq 'MAIN') {
            $readiness{db_missing}++;
            push @warnings, "Database file missing or inaccessible: $path";
        } elsif (-e $path || -l $path) {
            $readiness{db_missing}++;
            push @warnings, "Database auxiliary file inaccessible or not regular: $path";
        }
    }
    field("Distinct database candidates", $readiness{db_found} // 0);
    field("SQLite auxiliary files", $readiness{db_aux} // 0);
    report("WARN", $_) for @warnings;
    report('SKIP','Database integrity not checked; databases not opened');
}

# ----------------------------------------------------------------------------
# Storage footprint
# ----------------------------------------------------------------------------

sub audit_storage {
    heading('STORAGE FOOTPRINT');
    for my $path ($root, map { "$root/local_data/$_" } qw(debug log spots wcy wwv)) {
        next unless -d $path;
        my $size = capture('du','-skx','--',$path);
        if (defined $size && $size =~ /^(\d+)/) { my $kb = $1; $readiness{tree_kb} = $kb if $path eq $root; field($path,sprintf('%.2f GiB',$kb/1048576)); }
        else { report('UNKNOWN', "Size unavailable: $path"); }
    }
}

# ----------------------------------------------------------------------------
# Branch dependency documentation
# ----------------------------------------------------------------------------

sub audit_branch_docs {
    heading('BRANCH DEPENDENCY DOCUMENTATION');
    for my $name (qw(UPGRADE.mojo INSTALL README cpanfile)) {
        report('INFO', "Documentation present: $name") if -f "$root/$name";
    }
    report('N/A','Target branch not specified');
}

# ----------------------------------------------------------------------------
# Update readiness
# ----------------------------------------------------------------------------

sub readiness_check {
    my ($checks, $label, $status, $evidence, $action) = @_;
    push @$checks, {
        label => $label,
        status => $status,
        evidence => $evidence,
        action => $action,
    };
}

sub collect_readiness_checks {
    my @checks;
    my $r = \%readiness;

    my $os_state = $r->{os_lifecycle} // 'UNKNOWN';
    readiness_check(\@checks, 'OS lifecycle', $os_state =~ /^(?:UNKNOWN|ROLLING RELEASE)$/ ? 'UNKNOWN' : $os_state =~ /^(?:EOL|EXTENDED)/ ? 'WARN' : 'PASS', $os_state, 'Verify OS maintenance coverage and migrate obsolete releases.');
    readiness_check(\@checks, 'Package candidate coverage', ($r->{package_source}//'') eq 'LIVE' && ($r->{packages_checked}//0) > 0 && !($r->{packages_unresolved}//0) && !($r->{packages_missing}//0) ? 'PASS' : 'UNKNOWN', ($r->{package_source} // 'Unavailable').'; unresolved='.($r->{packages_unresolved}//0).'; missing='.($r->{packages_missing}//0), 'Verify dependency package updates using the native package manager.');
    readiness_check(\@checks, 'CPAN version coverage', !online_enabled() ? 'SKIP' : $r->{module_inventory_complete} && ($r->{modules_found}//0) && ($r->{cpan_checked}//0) == ($r->{modules_found}//0) && !($r->{cpan_unresolved}//0) ? 'PASS' : 'UNKNOWN', !online_enabled() ? 'Offline mode' : ($r->{cpan_checked}//0).' compared; unresolved='.($r->{cpan_unresolved}//0).'; absent='.($r->{modules_missing}//0), 'Verify unresolved installed Perl module versions against MetaCPAN.');
    readiness_check(\@checks, 'Installation structure',
        $r->{structure_missing} ? 'BLOCKER' : 'PASS',
        $r->{structure_missing} ? 'Required paths missing' : 'Core paths present',
        'Restore or locate the required installation paths.');

    readiness_check(\@checks, 'Git repository',
        $r->{git_present} ? 'PASS' : 'UNKNOWN',
        $r->{build} // 'Repository not verified',
        'Verify the repository and installed revision.');

    readiness_check(\@checks, 'Git working tree',
        !defined $r->{git_changes} ? 'UNKNOWN' : $r->{git_changes} ? 'WARN' : 'PASS',
        defined $r->{git_changes} ? "$r->{tracked} tracked; $r->{untracked} untracked" : 'Status unavailable',
        'Review and preserve local Git modifications and untracked files.');

    readiness_check(\@checks, 'Available memory',
        !defined $r->{ram_pct} ? 'UNKNOWN' : $r->{ram_pct} < 10 ? 'WARN' : 'PASS',
        defined $r->{ram_pct} ? sprintf('%.1f%% available; current host only', $r->{ram_pct}) : 'Unavailable',
        'Verify available RAM and the target update requirements.');

    my $space_known = defined $r->{disk_free} && defined $r->{tree_kb};
    my $space_ok = $space_known && $r->{disk_free} >= 2 * $r->{tree_kb};
    readiness_check(\@checks, 'Disk and staging capacity',
        !$space_known ? 'UNKNOWN' : !$r->{disk_free} ? 'BLOCKER' : $space_ok ? 'PASS' : 'WARN',
        $space_known ? sprintf('%.2f GiB free; %.2f GiB for two tree copies (estimate)', $r->{disk_free}/1048576, 2*$r->{tree_kb}/1048576) : 'Size or free space unavailable',
        'Calculate actual staging and backup requirements.');
    readiness_check(\@checks, 'Disk occupation',
        !defined $r->{disk_pct} ? 'UNKNOWN' : $r->{disk_pct} >= 80 ? 'WARN' : 'PASS',
        defined $r->{disk_pct} ? "$r->{disk_pct}% used" : 'Unavailable',
        'Review filesystem capacity.');

    readiness_check(\@checks, 'Free inodes',
        !defined $r->{inode_free} ? 'UNKNOWN' : !$r->{inode_free} ? 'BLOCKER' : 'PASS',
        defined $r->{inode_free} ? "$r->{inode_free} free; target demand not calculated" : 'Unavailable',
        'Verify inode capacity for the update.');

    readiness_check(\@checks, 'Startup mechanism',
        $r->{startup_failed} || $r->{manual_start} ? 'WARN' : 'UNKNOWN',
        join('; ', grep { length } ($r->{startup_failed} ? 'Failed service candidate' : '', $r->{manual_start} ? 'SSH shell inferred' : 'Stop/start procedure unverified')),
        'Confirm the correct stop and start procedure before updating.');

    readiness_check(\@checks, 'Database files',
        $r->{db_missing} || $r->{db_orphan} ? 'WARN' : $r->{db_inventory_incomplete} ? 'UNKNOWN' : $r->{db_found} ? 'PASS' : 'UNKNOWN',
        $r->{db_missing} || $r->{db_orphan} ? 'Missing/inaccessible database or orphan auxiliary file' : ($r->{db_found} // 0).' distinct database candidates found; metadata only',
        'Confirm the active database paths and accessibility.');

    readiness_check(\@checks, 'Runtime permissions',
        $sections{Filesystem}{WARN} || $sections{Filesystem}{ERROR} ? 'WARN' : 'SKIP',
        'Mode-bit inventory only; effective access not tested',
        'Review filesystem findings and verify access for the runtime user.');

    for my $item (
        ['OS / Perl compatibility', 'Target version unspecified', 'Verify OS and Perl compatibility with the intended release.'],
        ['Target dependencies', 'Target requirements and module loadability unverified', 'Verify the target dependencies and minimum versions.'],
        ['Database integrity', 'No database opened', 'Verify database integrity using a suitable separate procedure.', 'SKIP'],
        ['Backup feasibility', 'No backup created or validated', 'Verify backup scope, capacity and recoverability.', 'SKIP'],
        ['Rollback feasibility', 'No rollback tested', 'Confirm a tested rollback procedure.'],
        ['Target version', 'No target revision supplied', 'Identify the intended target revision.'],
    ) {
        readiness_check(\@checks, $item->[0], $item->[3] // ($item->[0] =~ /Target|compatibility/ ? 'N/A' : 'UNKNOWN'), $item->[1], $item->[2]);
    }
    readiness_check(\@checks, 'Perl module inventory',
        $r->{modules_missing} ? 'WARN' : $r->{modules_found} ? 'PASS' : 'UNKNOWN',
        ($r->{modules_found} // 0).' found; absent='.($r->{modules_missing}//0).'; unknown version='.($r->{module_version_unknown}//0).'; static only',
        'Review missing baseline modules.');
    readiness_check(\@checks, 'Listening sockets',
        !$r->{sockets_seen} ? 'UNKNOWN' : $r->{node_sockets} ? 'PASS' : @process_owners ? 'WARN' : 'N/A',
        ($r->{node_sockets} // 0).' node sockets identified',
        'Review node listener configuration.');
    return @checks;
}

sub audit_readiness {
    my @checks = collect_readiness_checks();
    my %totals;
    $totals{$_->{status}}++ for @checks;
    my $blockers = $totals{BLOCKER} // 0;
    my $warnings = $totals{WARN} // 0;
    my $unknown = $totals{UNKNOWN} // 0;
    my $errors = $count{ERROR} // 0;
    my $result = $blockers ? 'NOT READY'
        : $errors ? 'UNKNOWN'
        : $warnings ? 'CONDITIONAL'
        : $unknown ? 'CONDITIONAL' : 'CONDITIONAL';

    heading('UPDATE READINESS');
    printf "%-27s %-9s %s\n", 'Check', 'Status', 'Evidence';
    printf "%-27s %-9s %s\n", '-' x 27, '-' x 9, '-' x 40;
    for my $check (@checks) {
        printf "%-27s %-9s %s\n", safe($check->{label}),
            $check->{status}, safe($check->{evidence});
    }

    heading('DEPENDENCY ASSESSMENT');
    field('Package version source', $readiness{package_source} // 'N/A');
    field('Packages checked', $readiness{packages_checked} // 0);
    field('Package updates identified', ($readiness{package_source}//'') =~ /^(?:LIVE|LIVE UPDATE LIST|LOCAL INDEX)$/ ? ($readiness{package_updates}//0) : 'NOT CHECKED');
    field('Packages not installed', $readiness{packages_missing} // 0);
    field('Package checks unresolved', $readiness{packages_unresolved} // 0);
    field('CPAN version source', online_enabled() ? 'MetaCPAN (best effort)' : 'SKIP (offline)');
    field('Perl modules found', $readiness{module_inventory_complete} ? ($readiness{modules_found}//0) : 'NOT CHECKED');
    field('Perl modules absent', $readiness{module_inventory_complete} ? ($readiness{modules_missing}//0) : 'NOT CHECKED');
    field('Perl versions unknown', $readiness{module_inventory_complete} ? ($readiness{module_version_unknown}//0) : 'NOT CHECKED');
    field('CPAN comparisons', $readiness{cpan_checked} // 0);
    field('Newer CPAN releases', online_enabled() && ($readiness{cpan_checked}//0) ? ($readiness{cpan_updates}//0) : 'NOT CHECKED');
    field('CPAN checks unresolved', online_enabled() ? ($readiness{cpan_unresolved} // 0) : 'NOT CHECKED (offline)');
    field('Package version matches', $readiness{package_matches} // 0);
    field('CPAN version matches', $readiness{cpan_matches} // 0);
    field('Installed newer than CPAN', $readiness{cpan_newer_installed} // 0);
    field('Packages no update listed', $readiness{packages_no_update_listed} // 0) if ($readiness{package_source}//'') eq 'LIVE UPDATE LIST';
    field('Security classification', $readiness{security_source} // 'NOT CHECKED (per dependency)');
    field('Host security patch source', $readiness{host_security_source}) if $readiness{host_security_source};
    field('Host security patch status', $readiness{host_security_status}) if $readiness{host_security_status};
    field('Security update hints', $readiness{security_positive} // 0) if $readiness{security_source};
    print "Security hints are not a vulnerability assessment; zero hints does not prove security.\n" if $readiness{security_source};
    print "Arch/Alpine security hints cover only audited package candidates and published fixes, not all vulnerabilities.\n" if $manager =~ /^(?:PACMAN|APK)$/ && $readiness{security_source};
    heading('UPDATE OPPORTUNITIES');
    field('Package candidates newer', ($readiness{package_source}//'') =~ /^(?:LIVE|LIVE UPDATE LIST|LOCAL INDEX)$/ ? ($readiness{package_updates}//0) : 'NOT CHECKED');
    my $cpan_coverage = online_enabled() && ($readiness{cpan_checked}//0);
    field('SITE modules newer on CPAN', $cpan_coverage ? ($readiness{newer_SITE}//0) : 'NOT CHECKED');
    for my $origin (qw(APT RPM ZYPPER PACMAN APK)) {
        field("$origin modules newer on CPAN", $cpan_coverage ? ($readiness{"newer_$origin"}//0) : 'NOT CHECKED') if $origin eq $manager;
    }
    field('Of these, CORE modules', $cpan_coverage ? ($readiness{newer_core}//0) : 'NOT CHECKED');
    field('Unknown origin newer on CPAN', $cpan_coverage ? ($readiness{newer_UNKNOWN}//0) : 'NOT CHECKED');
    for my $group ('Native package updates', 'CPANM candidates (SITE external)', 'Manual compatibility review') {
        print "\n$group\n";
        printf "%-30s %-24s %-24s %-14s %s\n", 'Component', 'Installed', 'Newer', 'Origin/type', 'Possible action (not executed)';
        print join(' ', map { '-' x $_ } (30,24,24,14,30)), "\n";
        my @rows = grep {
            $group eq 'Native package updates' ? $_->[3] =~ /^(?:APT|RPM|ZYPPER|PACMAN|APK)$/ :
            $group eq 'CPANM candidates (SITE external)' ? $_->[3] eq 'SITE/EXTERNAL' :
            $_->[3] !~ /^(?:APT|RPM|ZYPPER|PACMAN|APK)$/ && $_->[3] ne 'SITE/EXTERNAL'
        } @opportunities;
        for my $row (@rows) {
            printf "%-30s %-24s %-24s %-14s %s\n", map { safe($_) } @$row;
        }
        print (($group eq 'Native package updates' && ($readiness{package_source}//'') !~ /^(?:LIVE|LIVE UPDATE LIST|LOCAL INDEX)$/) ? "Repository candidates NOT CHECKED.\n" : ($group ne 'Native package updates' && !$cpan_coverage) ? "CPAN comparisons NOT CHECKED.\n" : "None identified in completed checks (not proof of full coverage).\n") unless @rows;
    }
    print "No newer versions identified in completed checks; unchecked sources may still contain updates.\n" unless @opportunities;
    print "CPAN releases require compatibility review; SITE commands assume matching Perl and installation paths.\n";
    heading('UPDATE ASSESSMENT');
    field('Installed build', $readiness{build} // 'UNKNOWN');
    field('Detected node processes', scalar @process_owners);
    field('DXWeb', $readiness{web_dxweb});
    field('DXWeb Admin', $readiness{'web_dxweb-admin'});
    field('Update readiness', $result);
    field('Known update blockers', $blockers);
    field('Readiness warnings', $warnings);
    field('Unresolved checks', $unknown);
    field('Skipped checks', $totals{SKIP} // 0);
    field('Not applicable', $totals{'N/A'} // 0);
    field('Other audit errors', $errors);
    field('Unattended update', $result eq 'READY' ? 'PREFLIGHT PASSED' : 'NOT ADVISED');
    print "Assessment is local only; not a certification of target compatibility.\n";

    heading('RECOMMENDED ACTIONS');
    my $number = 0;
    my %seen;
    for my $status (qw(BLOCKER WARN UNKNOWN SKIP)) {
        for my $check (@checks) {
            next unless $check->{status} eq $status;
            next if $seen{$check->{action}}++;
            printf "%d. [%s] %s\n", ++$number, $status, $check->{action};
        }
    }
    for my $level (qw(ERROR WARN)) {
        for my $item (@{$findings{$level} // []}) {
            next if $item->[0] eq 'System' && $item->[1] =~ /^Space: / && grep { $_->{label} eq 'Disk occupation' && $_->{status} eq 'WARN' } @checks;
            next if $item->[0] eq 'Startup' && $item->[1] =~ /^dxspider\.service is in failed state/ && grep { $_->{label} eq 'Startup mechanism' && $_->{status} eq 'WARN' } @checks;
            next if $item->[0] eq 'System' && $item->[1] =~ /^OS lifecycle:/ && grep { $_->{label} eq 'OS lifecycle' && $_->{status} eq 'WARN' } @checks;
            my $action = "Review [$item->[0]] $item->[1]";
            next if $seen{$action}++;
            printf "%d. [%s] %s\n", ++$number, $level, $action;
        }
    }
    print "None.\n" unless $number;
}

# ----------------------------------------------------------------------------
# Report and exit status
# ----------------------------------------------------------------------------

sub audit_summary {
    heading('OWNER DISTRIBUTION');
    for my $k (sort keys %owners) {
        print safe(owner(split /:/,$k))," : $owners{$k}\n";
    }
    heading('MODE DISTRIBUTION');
    for my $k (sort keys %modes) {
        print "$k : $modes{$k}\n";
    }
    heading('AUDIT SUMMARY');
    for my $name (sort keys %sections) {
        my $r = $sections{$name};
        field($name, $r->{ERROR} ? 'ERROR' : $r->{WARN} ? 'WARN' : $r->{UNKNOWN} ? 'UNKNOWN' : $r->{OK} ? 'PASS' : 'INVENTORY');
    }
    heading('SECTION SUMMARY');
    printf "%-20s %6s %6s %6s %8s\n", 'Section', 'OK', 'WARN', 'ERROR', 'UNKNOWN';
    printf "%-20s %6s %6s %6s %8s\n", '-' x 20, '-' x 6, '-' x 6, '-' x 6, '-' x 8;
    for my $name (sort keys %sections) {
        printf "%-20s %6d %6d %6d %8d\n", $name, map { $sections{$name}{$_} // 0 } qw(OK WARN ERROR UNKNOWN);
    }
    for my $level (qw(WARN ERROR UNKNOWN)) {
        my $n = $count{$level} // 0;
        heading("$level DETAILS ($n)");
        for my $item (@{$findings{$level} // []}) {
            print "[$item->[0]] $item->[1]\n";
        }
        print "None.\n" unless $n;
    }
    heading('SUMMARY');
    print "Entries: $total\n";
    print 'Overall: ', ($count{ERROR} ? 'ERROR' : $count{WARN} ? 'REVIEW' : $count{UNKNOWN} ? 'INCOMPLETE' : 'OK'), "\n";
    for my $k (qw(OK INFO WARN ERROR UNKNOWN SKIP N/A)) {
        print "$k: ",($count{$k}//0),"\n";
    }
    print "Warnings and unknown checks require review; no intentional changes made.\n";
    return (($count{ERROR}//0)?2:(($count{WARN}//0)||($count{UNKNOWN}//0))?1:0);
}

# ----------------------------------------------------------------------------
# Main entry point
# ----------------------------------------------------------------------------

sub main {
    @ARGV == 1 or die "Usage: perl $0 /physical/spider/path\n";
    $root = abs_path($ARGV[0]);
    defined($root) && -d $root && $root ne '/'
    or die "Invalid installation directory\n";

    heading("DXSpider installation audit v$VERSION");
    field('UTC', strftime('%Y-%m-%d %H:%M:%SZ', gmtime));
    field('Installation root', $root);
    my ($gid) = split /\s+/, $);
    field('Audit user', getpwuid($>) // $>);
    field('Audit group', getgrgid($gid) // $gid);
    field('Effective UID', $>);
    field('Effective GID', $gid);
    field('Audit privileges', $> == 0 ? 'ROOT' : 'UNPRIVILEGED');
    report('WARN', 'Non-root audit: diagnostic coverage may be limited') if $> != 0;
    $section = "System";
    audit_host();
    $section = "Configuration";
    audit_configuration();
    $section = "Installation";
    audit_installation();
    $section = "Process";
    audit_processes();
    $section = "Startup";
    audit_startup();
    $section = "Git";
    audit_git();
    $section = "Dependencies";
    audit_dependencies();
    $section = "Filesystem";
    audit_filesystem();
    report('SKIP', 'Runtime write access not tested: no files created; ACL and mount restrictions may affect access.');
    $section = "DXWeb";
    audit_web_services();
    $section = "Sockets";
    audit_sockets();
    $section = "Databases";
    audit_databases();
    $section = "Storage";
    audit_storage();
    $section = "Branch documentation";
    audit_branch_docs();
    my $exit_status = audit_summary();
    audit_readiness();
    return $exit_status;
}

exit main();
