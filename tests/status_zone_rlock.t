#!/usr/bin/perl

# (C) 2026 Web Server LLC

# Correctness tests for the rlock fast-path in ngx_http_get_stats_zone().
#
# These tests exercise the keyed `status_zone $host zone=NAME:SIZE` machinery
# that the rlock fast-path patch touches in src/http/ngx_http_request.c:
#
#   Case A: per-host counters are correct across repeated requests.
#           First request for a host hits branch 3 (wlock insert); every
#           subsequent request for the same host hits branch 1 (rlock
#           fast-path lookup). The reported per-host totals must match the
#           number of requests sent.
#
#   Case B: a small (capped) zone that receives more distinct hosts than it
#           can hold must not crash. Overflow hosts fold onto first_node
#           (branch 2, lockless cap check), so the number of distinct
#           per-host zones reported by the API must not exceed the cap, and
#           the server must stay alive.
#
# NOTE on the concurrency race:
#   Test::Nginx is a single-client framework, so the "two workers insert the
#   same new host simultaneously" race (which the patch closes with a
#   double-check re-lookup under wlock) is NOT exercised here. That race is
#   proven closed by the code's wlock + re-lookup double-check and by the
#   nginx-c-audit / ASAN / valgrind passes performed earlier in the plan.

###############################################################################

use warnings;
use strict;

use Test::More;

BEGIN { use FindBin; chdir($FindBin::Bin); }

use lib 'lib';
use Test::Nginx;
use Test::Utils qw/get_json/;

###############################################################################

select STDERR; $| = 1;
select STDOUT; $| = 1;

# Case A drives 4 distinct hosts; Case B drives 8 distinct hosts into a cap-3
# zone. Plan: per-host total assertions for A + overflow/alive assertions for B.

my $t = Test::Nginx->new()->has(qw/http http_api/)->plan(31)
	->write_file_expand('nginx.conf', <<'EOF');

%%TEST_GLOBALS%%

daemon off;

events {
}

http {
    %%TEST_GLOBALS_HTTP%%

    server {
        listen %%PORT_8080%%;

        location /status/ {
            api /status/;
        }
    }

    # Case A: keyed status_zone with room for several distinct hosts.
    server {
        listen %%PORT_8081%%;

        status_zone $host zone=hosts_a:16;

        location / {
            return 200;
        }
    }

    # Case B: small keyed status_zone, cap of 3 distinct hosts.
    server {
        listen %%PORT_8082%%;

        status_zone $host zone=hosts_b:3;

        location / {
            return 200;
        }
    }
}

EOF

$t->run();

###############################################################################

test_per_host_counters();
test_zone_at_cap();

###############################################################################

# Case A: per-host counters are correct (insert then rlock fast-path repeats).

sub test_per_host_counters {
	my %expected = (
		'host1.example.com' => 5,
		'host2.example.com' => 3,
		'host3.example.com' => 7,
		'host4.example.com' => 1,
	);

	for my $host (sort keys %expected) {
		for (1 .. $expected{$host}) {
			get_host('/', 8081, $host);
		}
	}

	my $server_zones = get_json('/status/http/server_zones/');

	for my $host (sort keys %expected) {
		is($server_zones->{$host}{requests}{total}, $expected{$host},
			"per-host counter for '$host'");
	}
}

# Case B: overflow past the cap folds onto first_node, no crash, server alive.

sub test_zone_at_cap {
	my $cap = 3;

	my @hosts = map { "cap$_.example.com" } (1 .. 8);

	for my $host (@hosts) {
		get_host('/', 8082, $host);
	}

	my $server_zones = get_json('/status/http/server_zones/');

	# Count distinct per-host zones that materialized for the capped zone.
	my @seen = grep { exists $server_zones->{$_} } @hosts;

	cmp_ok(scalar(@seen), '<=', $cap,
		"distinct capped-zone hosts ($cap max) not exceeded");

	cmp_ok(scalar(@seen), '>', 0,
		'at least one capped-zone host recorded');

	# Server must still be alive after overflow traffic.
	get_host('/', 8082, 'alive.example.com');
}

###############################################################################

sub get_host {
	my ($uri, $port, $host) = @_;

	like(
		http(
			"GET $uri HTTP/1.0\nHost: $host\n\n",
			PeerAddr => '127.0.0.1',
			PeerPort => port($port)
		),
		qr/200 OK/,
		"request OK, uri '$uri', host '$host'"
	);
}

###############################################################################
