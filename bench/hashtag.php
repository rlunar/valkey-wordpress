<?php
/**
 * Hash tags or not: MGET/MSET of 100 keys spread over all slots (GLIDE splits per slot and runs
 * the parts in parallel) vs the same keys in one slot ({group} hash tag).
 *   php hashtag.php <seed-host> <password> [iterations]
 */
[ , $host, $password ] = $argv;
$iterations = (int) ( $argv[3] ?? 2000 );
$c          = new ValkeyGlideCluster( addresses: array( array( 'host' => $host, 'port' => 6379 ) ), credentials: array( 'password' => $password ) );

$percentile = static function ( array $samples, float $p ): float {
	sort( $samples );
	return $samples[ (int) floor( ( count( $samples ) - 1 ) * $p ) ];
};
foreach ( array( 'spread' => 'wp:1:posts:', 'hash-tag' => '{wp:1:posts}:' ) as $label => $prefix ) {
	$pairs = array();
	for ( $i = 0; $i < 100; $i++ ) {
		$pairs[ $prefix . $i ] = str_repeat( 'x', 512 );
	}
	$keys = array_keys( $pairs );
	$c->mset( $pairs );
	$get = array();
	$set = array();
	for ( $n = 0; $n < $iterations; $n++ ) {
		$t = hrtime( true );
		$c->mget( $keys );
		$get[] = ( hrtime( true ) - $t ) / 1e6;
		$t     = hrtime( true );
		$c->mset( $pairs );
		$set[] = ( hrtime( true ) - $t ) / 1e6;
	}
	printf( "%-9s mget100 p50=%.3fms p99=%.3fms | mset100 p50=%.3fms p99=%.3fms\n", $label, $percentile( $get, 0.5 ), $percentile( $get, 0.99 ), $percentile( $set, 0.5 ), $percentile( $set, 0.99 ) );
	$c->unlink( $keys );
}
