# resolver.pl <log>: a name server on 127.0.0.1 port 53 (UDP) for the
# Linux runs of the engine suite, made the host's only one
# (/etc/resolv.conf). It answers every question NXDOMAIN, at once, and
# appends a line "<epoch secs> <name>" to <log> for each name it is asked,
# which E45 (core/web/tests/support/dns.rs, JNV_DNS_LOG) reads. Needs root
# for the port. Ends by itself after JNV_DNS_SECS seconds (default 7200).
# Only modules of perl-base, which the slim images have.
use strict;
use warnings;
use Config;
use IO::Socket::INET;

$| = 1;
alarm($ENV{JNV_DNS_SECS} || 7200);

# gettimeofday by its syscall number (perl-base has no Time::HiRes);
# whole seconds on a machine of another kind.
my %gettimeofday = (aarch64 => 169, x86_64 => 96);
my ($arch) = $Config{archname} =~ /^([^-]+)/;
my $nr = $gettimeofday{$arch // ''};
sub now {
  return time() unless defined $nr;
  my $b = "\0" x 16;
  return time() if syscall($nr, $b, 0) != 0;
  my ($s, $u) = unpack('q q', $b);
  return $s + $u / 1e6;
}

my $log = shift @ARGV or die "usage: resolver.pl <log>\n";
my $s = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 53, Proto => 'udp', ReuseAddr => 1)
  or die "resolver.pl: cannot bind 127.0.0.1:53: $!\n";
open(my $out, '>>', $log) or die "resolver.pl: $log: $!\n";
select($out); $| = 1; select(STDOUT);

while (1) {
  my $peer = $s->recv(my $m, 4096);
  next unless defined $peer && length($m) >= 12;
  my ($id, $flags, $qd) = unpack('n n n', $m);
  next if ($flags & 0x8000) || $qd == 0;
  # The first question's name (a query's first name is never compressed).
  my ($i, @labels) = (12);
  while ($i < length($m)) {
    my $n = ord(substr($m, $i, 1));
    last if $n == 0 || $n >= 0xc0;
    push @labels, substr($m, $i + 1, $n);
    $i += $n + 1;
  }
  next if $i + 5 > length($m);
  my $name = join('.', @labels);
  printf $out "%.3f %s\n", now(), $name;
  # NXDOMAIN, recursion available, with that one question.
  my $reply = pack('n n n n n n', $id, 0x8000 | ($flags & 0x7900) | 0x0080 | 3, 1, 0, 0, 0) . substr($m, 12, $i + 5 - 12);
  $s->send($reply, 0, $peer);
}
