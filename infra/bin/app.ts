#!/usr/bin/env node
import { App, Tags, Validations } from 'aws-cdk-lib';
import { AwsSolutionsChecks } from 'cdk-nag';
import { EdgeStack } from '../lib/edge-stack';
import { WordPressStack } from '../lib/wordpress-stack';

const app = new App();
const ctx = (key: string): string | undefined => {
  const v = app.node.tryGetContext(key);
  return v === undefined || v === '' ? undefined : String(v);
};

const account = ctx('account') ?? process.env.CDK_DEFAULT_ACCOUNT;
const region = ctx('region') ?? process.env.CDK_DEFAULT_REGION ?? 'us-west-2';
if (!account) {
  throw new Error('Set the target account: -c account=123456789012 (or AWS credentials for CDK_DEFAULT_ACCOUNT).');
}

// Fail closed: the site is only reachable from these CIDRs unless public=true is set on purpose.
const isPublic = ctx('public') === 'true';
const allowedCidrs = (ctx('allowedCidrs') ?? '').split(',').map((s) => s.trim()).filter(Boolean);
if (!isPublic && allowedCidrs.length === 0) {
  throw new Error('Set -c allowedCidrs=203.0.113.10/32[,...] (who may reach the site), or -c public=true to serve everyone.');
}

const edge = new EdgeStack(app, 'WordPressValkeyEdge', {
  env: { account, region: 'us-east-1' },
  crossRegionReferences: true,
  isPublic,
  allowedCidrs,
});

new WordPressStack(app, 'WordPressValkey', {
  env: { account, region },
  crossRegionReferences: true,
  terminationProtection: ctx('terminationProtection') !== 'false',
  webAclArn: edge.webAclArn,
  adminEmail: ctx('adminEmail') ?? 'admin@example.com',
  hostInstanceType: ctx('hostInstanceType') ?? 'c8g.large',
  // -c hostAmi=ami-... (deploy.sh pins the AMI node a runs, or HOST_AMI from infra/.env)
  hostAmi: ctx('hostAmi'),
  // -c nodeGenerations=c:1,a:2 (set by `deploy.sh replace <slot>`)
  nodeGenerations: Object.fromEntries((ctx('nodeGenerations') ?? '').split(',').map((s) => s.trim()).filter(Boolean)
    .map((kv) => { const [k, v] = kv.split(':'); return [k, Number(v)]; })
    .filter(([k, v]) => ['a', 'b', 'c'].includes(String(k)) && Number.isInteger(v) && Number(v) >= 0 && Number(v) < 50)),
});

Tags.of(app).add('project', 'wordpress-valkey');
Validations.of(app).addPlugins(new AwsSolutionsChecks(app, { verbose: true }));
