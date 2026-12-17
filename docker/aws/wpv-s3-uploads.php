<?php
/**
 * Plugin Name: WordPress Valkey lab - uploads in RustFS
 * Description: Loads S3-Uploads (humanmade, GPL-2.0) and points it at the private RustFS bucket.
 *              Browsers fetch uploads through OpenResty at /wp-content/uploads/, which signs reads.
 *
 * Settings come from the environment (Kubernetes ConfigMap and Secret): S3_UPLOADS_BUCKET,
 * S3_UPLOADS_ENDPOINT, S3_UPLOADS_REGION, S3_UPLOADS_KEY, S3_UPLOADS_SECRET.
 */

defined( 'ABSPATH' ) || exit;

$wpv_s3_env = static function ( string $name ): string {
	$v = getenv( $name );
	return false === $v ? '' : $v;
};
if ( '' === $wpv_s3_env( 'S3_UPLOADS_BUCKET' ) || ! is_readable( '/opt/wpv/s3-uploads/vendor/autoload.php' ) ) {
	return; // Not configured: WordPress keeps uploads on the local filesystem.
}

define( 'S3_UPLOADS_BUCKET', $wpv_s3_env( 'S3_UPLOADS_BUCKET' ) );
define( 'S3_UPLOADS_REGION', $wpv_s3_env( 'S3_UPLOADS_REGION' ) ?: 'us-east-1' );
define( 'S3_UPLOADS_KEY', $wpv_s3_env( 'S3_UPLOADS_KEY' ) );
define( 'S3_UPLOADS_SECRET', $wpv_s3_env( 'S3_UPLOADS_SECRET' ) );
define( 'S3_UPLOADS_BUCKET_URL', rtrim( (string) WP_HOME, '/' ) . '/wp-content' );
define( 'S3_UPLOADS_OBJECT_ACL', 'private' ); // the bucket has no public read; OpenResty signs GETs
define( 'S3_UPLOADS_HTTP_CACHE_CONTROL', 30 * DAY_IN_SECONDS );

$wpv_s3_endpoint = $wpv_s3_env( 'S3_UPLOADS_ENDPOINT' );
add_filter(
	's3_uploads_s3_client_params',
	static function ( array $params ) use ( $wpv_s3_endpoint ): array {
		$params['endpoint']                = $wpv_s3_endpoint;
		$params['use_path_style_endpoint'] = true;
		return $params;
	}
);
unset( $wpv_s3_env );

require_once '/opt/wpv/s3-uploads/vendor/autoload.php';
require_once '/opt/wpv/s3-uploads/vendor/humanmade/s3-uploads/inc/namespace.php';
add_action( 'plugins_loaded', 'S3_Uploads\\init', 0 );
