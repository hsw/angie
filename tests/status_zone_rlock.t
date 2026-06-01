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
#   Case B: a small (capped) zone flooded with many more distinct hosts than
#           it can hold. `zone=hosts_b:3` holds 3 distinct host nodes PLUS the
#           "hosts_b" zone-name aggregate (first_node). We flood far more than 3
#           distinct hosts: the first 3 insert, every host past the cap takes
#           branch 2 (lockless stats_count >= count -> first_node) and folds
#           into the aggregate. The test positively proves branch 2 fired: the
#           zone must fill to EXACTLY the cap (== 3, not merely <= 3, which
#           would pass even if the cap were never reached), and the "hosts_b"
#           aggregate's requests.total must equal the over-cap request count.
#           worker_processes is pinned to 1 so the single shared zone fills
#           deterministically. The server must also stay alive afterward.
#
# NOTE on the concurrency race:
#   Test::Nginx is a single-client framework, so the "two workers insert the
#   same new host simultaneously" race (which the patch closes with a
#   double-check re-lookup under wlock) is NOT exercised here. Note also that no
#   tool in this suite detects data races: ASan/UBSan and valgrind memcheck find
#   memory errors, not races, and the intentional lockless stats_count read is a
#   benign-by-design race. The race's safety therefore rests on the code audit
#   (the wlock + re-lookup double-check, reviewed via nginx-c-audit), not on any
#   automated race detector.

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

# Case A drives 4 distinct hosts (each with repeats); Case B floods 12 distinct
# hosts into a cap-3 zone. Plan: 19 Case-A requests + 4 per-host counter checks
# + 12 Case-B flood requests + 2 Case-B assertions (== cap, aggregate overflow)
# + 1 liveness request = 38.

my $t = Test::Nginx->new()->has(qw/http http_api/)->plan(38)
	->write_file_expand('nginx.conf', <<'EOF');

%%TEST_GLOBALS%%

daemon off;

# Pin to a single worker so Case B's capped zone fills deterministically: with
# one worker reaching stats_count the cap is reached in a single pass, making
# the == cap and aggregate-overflow assertions reliable.
worker_processes 1;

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
	# every host gets >1 request so each exercises BOTH branch 3 (wlock insert
	# on the first request) AND branch 1 (rlock fast-path on the repeats).
	my %expected = (
		'host1.example.com' => 5,
		'host2.example.com' => 3,
		'host3.example.com' => 7,
		'host4.example.com' => 4,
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

# Case B: flood >> cap. The zone fills to EXACTLY the cap and the zone-name
# aggregate (first_node) absorbs every over-cap request (branch 2). No crash,
# server stays alive.

sub test_zone_at_cap {
	my $cap = 3;                  # zone=hosts_b:3 holds 3 distinct host nodes
	my $overflow = 12;            # >> cap, so the cap is reached and branch 2 fires
	my $overflow_reqs = $overflow - $cap;   # requests that fold onto first_node

	# one request per distinct host, flooding far past the cap.
	my @hosts = map { "cap$_.example.com" } (1 .. $overflow);

	for my $host (@hosts) {
		get_host('/', 8082, $host);
	}

	my $server_zones = get_json('/status/http/server_zones/');

	# (1) the zone must fill to EXACTLY the cap. With overflow >> cap this is
	# == cap, not just <= cap: a less-than result would mean the cap was never
	# reached and branch 2 never fired (a vacuous pass).
	my @seen = grep { exists $server_zones->{$_} } @hosts;

	is(scalar(@seen), $cap,
		"capped zone filled to exactly the cap ($cap) — branch 2 fired");

	# (2) the "hosts_b" zone-name aggregate (first_node) must have absorbed
	# every over-cap request. This is what proves overflow actually routed to
	# first_node rather than being silently dropped.
	is($server_zones->{hosts_b}{requests}{total}, $overflow_reqs,
		"aggregate (first_node) absorbed $overflow_reqs overflow requests");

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
