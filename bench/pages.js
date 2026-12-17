// k6 page mix for WordPress object cache comparisons.
// Runs inside the compose network against OpenResty (no published port needed):
//   docker run --rm --network wordpress_default -v "$PWD/bench:/bench" grafana/k6 run /bench/pages.js
//
// Mix: home 30%, single post 40%, category archive 15%, search 15%. Constant arrival rate,
// so both plugins get the same offered load and latency percentiles are comparable.
import http from 'k6/http';
import { check } from 'k6';

const posts = open('/bench/post-ids.txt').split('\n').filter(Boolean);
const cats = open('/bench/category-ids.txt').split('\n').filter(Boolean);
const words = ['lorem', 'ipsum', 'dolor', 'sit', 'amet', 'hello', 'world', 'valkey'];

const BASE = __ENV.BASE || 'http://openresty';
const HOST = __ENV.HOST_HEADER || 'localhost:8080'; // WordPress siteurl host
const RATE = Number(__ENV.RATE || 100);
const DURATION = __ENV.DURATION || '60s';

export const options = {
  discardResponseBodies: true,
  scenarios: {
    pages: {
      executor: 'constant-arrival-rate',
      rate: RATE,
      timeUnit: '1s',
      duration: DURATION,
      preAllocatedVUs: 50,
      maxVUs: 200,
    },
  },
  summaryTrendStats: ['avg', 'p(50)', 'p(95)', 'p(99)', 'max'],
};

const pick = (list) => list[Math.floor(Math.random() * list.length)];

export default function () {
  const r = Math.random();
  let path;
  if (r < 0.30) path = '/';
  else if (r < 0.70) path = `/?p=${pick(posts)}`;
  else if (r < 0.85) path = `/?cat=${pick(cats)}`;
  else path = `/?s=${pick(words)}`;
  const res = http.get(`${BASE}${path}`, { headers: { Host: HOST }, redirects: 0, tags: { name: path.split('=')[0] } });
  check(res, { 'status 200': (x) => x.status === 200 });
}
