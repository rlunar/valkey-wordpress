<?php
/**
 * Plugin Name: WordPress + Valkey loopback
 * Description: Sends WordPress's requests to its own URL (wp-cron, Site Health, REST loopbacks)
 *              to OpenResty in the same ECS task instead of out through NAT and CloudFront,
 *              where the WAF allow list blocks them.
 */

defined( 'ABSPATH' ) || exit;

add_filter(
	'pre_http_request',
	static function ( $response, array $args, string $url ) {
		static $in_loopback = false;
		$home = home_url();
		if ( $in_loopback || 0 !== strpos( $url, $home ) ) {
			return $response;
		}
		$host = (string) wp_parse_url( $home, PHP_URL_HOST );
		$args['headers'] = array_merge(
			(array) ( $args['headers'] ?? array() ),
			array(
				'Host'                       => $host,
				'X-Wpv-Loopback'            => '1',
			)
		);
		$args['sslverify'] = false;
		$in_loopback       = true;
		$result            = wp_remote_request( 'http://127.0.0.1:8080' . substr( $url, strlen( $home ) ), $args );
		$in_loopback       = false;
		return $result;
	},
	10,
	3
);
