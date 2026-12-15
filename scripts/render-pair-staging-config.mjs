// Local-only rendering. Stage name and bucket cannot be overridden. Never deploy this fixture from a local shell.
const [host, zone, image] = process.argv.slice(2);
if (!host || !zone || !/^[a-z0-9-]+(?:\.[a-z0-9-]+)+$/.test(host) ||
    !/^[a-f0-9]{32}$/.test(zone) ||
    !/^(?:release-verify|pair-verify)\./.test(host) || host.endsWith('.workers.dev') ||
    !/^(?:registry\.cloudflare\.com\/[a-f0-9]{32}\/readerpod-edge-gateway-release-verify-djangobackendcontainer)@sha256:[a-f0-9]{64}$/.test(image ?? '')) {
  throw Error('Exact approved isolated hostname, zone ID and release-verify image digest are required');
}
const name = 'readerpod-edge-gateway-release-verify';
const bucket = name + '-content';
console.log(JSON.stringify({
  name, main: 'workers/index.ts', compatibility_date: '2026-12-01',
  compatibility_flags: ['nodejs_als', 'fetch_redirect_error'],
  workers_dev: false, preview_urls: false,
  routes: [{pattern: host, zone_id: zone, custom_domain: true}],
  vars: {RELEASE_VERIFY_HOST: host, CLOUDFLARE_R2_BUCKET: bucket, RELEASE_VERIFY_STAGE: 'true'},
  version_metadata: { binding: 'RELEASE_VERSION' },
  containers: [{class_name:'DjangoBackendContainer', image, instance_type:'standard-1', max_instances:1}],
  durable_objects: { bindings: [{name:'DJANGO_BACKEND', class_name:'DjangoBackendContainer'}] },
  migrations: [{tag:'v1', new_sqlite_classes:['DjangoBackendContainer']}],
  r2_buckets: [{binding:'CONTENT_BUCKET', bucket_name:bucket}],
}, null, 2));
