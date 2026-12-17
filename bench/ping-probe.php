<?php
/**
 * Measures how long a Valkey server stops answering: PING in a tight loop for N seconds,
 * reporting the worst round trip and how many exceeded 10 ms / 100 ms. Stops when <out.json>.stop
 * exists, or after <seconds>.
 *   php ping-probe.php <host> <password> <seconds> <out.json>
 */
[ , $host, $password, $seconds, $out ] = $argv;
$c = new ValkeyGlide();
$c->connect( addresses: array( array( 'host' => $host, 'port' => 6379 ) ), credentials: array( 'password' => $password ), request_timeout: 60000 );
$end   = microtime( true ) + (float) $seconds;
$max   = 0.0;
$n     = 0;
$slow  = array( 'over_10ms' => 0, 'over_100ms' => 0 );
while ( microtime( true ) < $end && ! file_exists( $out . '.stop' ) ) {
	$t = hrtime( true );
	$c->ping();
	$ms   = ( hrtime( true ) - $t ) / 1e6;
	$max  = max( $max, $ms );
	$slow['over_10ms']  += $ms > 10 ? 1 : 0;
	$slow['over_100ms'] += $ms > 100 ? 1 : 0;
	++$n;
}
file_put_contents( $out, json_encode( array( 'pings' => $n, 'max_ms' => round( $max, 1 ) ) + $slow ) );
