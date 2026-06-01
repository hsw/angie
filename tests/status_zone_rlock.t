#!/usr/bin/perl

# (C) 2026 Web Server LLC

# Tests for keyed http 'status_zone $host': per-host counters and the
# at-cap overflow onto the zone-name aggregate (first_node).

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

my $t = Test::Nginx->new()->has(qw/http http_api/)->plan(38)
	->write_file_expand('nginx.conf', <<'EOF');

%%TEST_GLOBALS%%

daemon off;

# single worker so the capped zone fills deterministically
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

    server {
        listen %%PORT_8081%%;

        status_zone $host zone=hosts_a:16;

        location / {
            return 200;
        }
    }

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

sub test_per_host_counters {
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

sub test_zone_at_cap {
	my $cap = 3;
	my $overflow = 12;

	my @hosts = map { "cap$_.example.com" } (1 .. $overflow);

	for my $host (@hosts) {
		get_host('/', 8082, $host);
	}

	my $server_zones = get_json('/status/http/server_zones/');

	# zone fills to exactly the cap; hosts past it fold onto first_node
	my @seen = grep { exists $server_zones->{$_} } @hosts;

	is(scalar(@seen), $cap, 'capped zone filled to the cap');

	is($server_zones->{hosts_b}{requests}{total}, $overflow - $cap,
		'aggregate absorbed the over-cap requests');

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
