<?php
/**
 * While a primary is down: how long does one read take, on the dead shard and on a live one?
 * Uses the plugin's Factory, so it measures the plugin's timeouts and reconnect settings.
 *   php failover-timing.php <seed-hosts,comma> <password> <dead-slot-key> <live-slot-key> <seconds> [request_timeout_ms] [connect_timeout_ms]
 */
require '/plugin/src/autoload.php';
[ , $seeds, $password, $dead_key, $live_key, $seconds ] = $argv;
$settings = array(
	'WP_VALKEY_MODE'               => 'cluster',
	'WP_VALKEY_SERVERS'            => $seeds,
	'WP_VALKEY_PASSWORD'           => $password,
	'WP_VALKEY_PERSISTENT'         => false,
	'WP_VALKEY_TIMEOUT_MS'         => $argv[6] ?? null,
	'WP_VALKEY_CONNECT_TIMEOUT_MS' => $argv[7] ?? null,
);
$config  = Valkey\ObjectCache\Config::from_environment( fn( $n ) => $settings[ $n ] ?? null, 'wp' );
$factory = new Valkey\ObjectCache\Connection\Factory( $config, 'bench' );
$end     = microtime( true ) + (float) $seconds;
while ( microtime( true ) < $end ) {
	$row = array( gmdate( 'H:i:s' ) );
	// A fresh client per sample, like a request on a worker whose persistent client was dropped.
	$t = hrtime( true );
	try {
		$c = $factory->create();
	} catch ( Throwable $e ) {
		$c = null;
	}
	$row[] = sprintf( 'connect=%5.0fms', ( hrtime( true ) - $t ) / 1e6 );
	foreach ( array( 'dead' => $dead_key, 'live' => $live_key ) as $label => $key ) {
		$t = hrtime( true );
		try {
			$r = null === $c ? 'noclient' : ( false === $c->get( $key ) ? 'miss/err' : 'hit' );
		} catch ( Throwable $e ) {
			$r = 'exception';
		}
		$row[] = sprintf( '%s=%5.0fms(%s)', $label, ( hrtime( true ) - $t ) / 1e6, $r );
	}
	echo implode( '  ', $row ), "\n";
	usleep( 500000 );
}
