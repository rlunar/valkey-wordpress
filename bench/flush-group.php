<?php
/**
 * One group flush, three ways, timed from the client:
 *   lua        Redis Object Cache's selective/group flush: one EVAL that SCANs the keyspace and DELs matches
 *              (script copied from redis-cache includes/object-cache.php lua_flush_closure()).
 *   scan       Valkey Object Cache's SCAN (COUNT 1000) + batched UNLINK from the client.
 *   generation Valkey Object Cache's generation flush: one HINCRBY.
 *   php flush-group.php <host> <password> <method> <match-prefix>
 */
[ , $host, $password, $method, $prefix ] = $argv;
$c = new ValkeyGlide();
$c->connect( addresses: array( array( 'host' => $host, 'port' => 6379 ) ), credentials: array( 'password' => $password ), request_timeout: 600000 );
$t       = hrtime( true );
$deleted = 0;
switch ( $method ) {
	case 'lua':
		$script = <<<LUA
local cur = 0
local i = 0
local tmp
repeat
    tmp = redis.call('SCAN', cur, 'MATCH', '{$prefix}*')
    cur = tonumber(tmp[1])
    if tmp[2] then
        for _, v in pairs(tmp[2]) do
            redis.call('del', v)
            i = i + 1
        end
    end
until 0 == cur
return i
LUA;
		$deleted = (int) $c->eval( $script );
		break;
	case 'scan':
		$it = null;
		do {
			$keys = $c->scan( $it, $prefix . '*', 1000 );
			if ( is_array( $keys ) && array() !== $keys ) {
				$deleted += (int) $c->unlink( $keys );
			}
		} while ( is_string( $it ) && '0' !== $it );
		break;
	case 'generation':
		$c->hIncrBy( 'wp:gens', 'posts', 1 );
		break;
}
printf( "%s\t%.1f ms\tdeleted=%d\n", $method, ( hrtime( true ) - $t ) / 1e6, $deleted );
