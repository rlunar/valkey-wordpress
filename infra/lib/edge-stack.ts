import { ArnFormat, RemovalPolicy, Stack, StackProps } from 'aws-cdk-lib';
import * as logs from 'aws-cdk-lib/aws-logs';
import * as wafv2 from 'aws-cdk-lib/aws-wafv2';
import { Construct } from 'constructs';

export interface EdgeStackProps extends StackProps {
  readonly isPublic: boolean;
  readonly allowedCidrs: string[];
}

/** The CloudFront web ACL. CloudFront-scoped WAF resources must live in us-east-1. */
export class EdgeStack extends Stack {
  public readonly webAclArn: string;

  constructor(scope: Construct, id: string, props: EdgeStackProps) {
    super(scope, id, props);

    const visibility = (metricName: string) => ({
      cloudWatchMetricsEnabled: true,
      metricName,
      // Sampled requests can expose cookies and tokens; keep them off.
      sampledRequestsEnabled: false,
    });
    const managed = (name: string, priority: number, overrideCount: string[] = []): wafv2.CfnWebACL.RuleProperty => ({
      name,
      priority,
      overrideAction: { none: {} },
      statement: {
        managedRuleGroupStatement: {
          vendorName: 'AWS',
          name,
          ruleActionOverrides: overrideCount.map((r) => ({ name: r, actionToUse: { count: {} } })),
        },
      },
      visibilityConfig: visibility(name),
    });

    const rules: wafv2.CfnWebACL.RuleProperty[] = [
      managed('AWSManagedRulesAmazonIpReputationList', 0),
      // Media uploads exceed the 8 KB body inspection limit; count instead of block.
      managed('AWSManagedRulesCommonRuleSet', 1, ['SizeRestrictions_BODY']),
      managed('AWSManagedRulesKnownBadInputsRuleSet', 2),
      managed('AWSManagedRulesSQLiRuleSet', 3),
      managed('AWSManagedRulesPHPRuleSet', 4),
      managed('AWSManagedRulesWordPressRuleSet', 5),
      {
        name: 'RateLimitPerIp',
        priority: 6,
        action: { block: {} },
        statement: { rateBasedStatement: { limit: 1000, aggregateKeyType: 'IP' } },
        visibilityConfig: visibility('RateLimitPerIp'),
      },
    ];

    if (!props.isPublic) {
      const v6 = props.allowedCidrs.filter((c) => c.includes(':'));
      const v4 = props.allowedCidrs.filter((c) => !c.includes(':'));
      const sets = [
        ...(v4.length ? [new wafv2.CfnIPSet(this, 'AllowedCidrs', { scope: 'CLOUDFRONT', ipAddressVersion: 'IPV4', addresses: v4 })] : []),
        ...(v6.length ? [new wafv2.CfnIPSet(this, 'AllowedCidrsV6', { scope: 'CLOUDFRONT', ipAddressVersion: 'IPV6', addresses: v6 })] : []),
      ];
      const refs = sets.map((s) => ({ ipSetReferenceStatement: { arn: s.attrArn } }));
      rules.push({
        name: 'AllowListedCidrs',
        priority: 7,
        action: { allow: {} },
        statement: refs.length === 1 ? refs[0] : { orStatement: { statements: refs } },
        visibilityConfig: visibility('AllowListedCidrs'),
      });
    }

    const acl = new wafv2.CfnWebACL(this, 'WebAcl', {
      scope: 'CLOUDFRONT',
      // Not public: anything not explicitly allowed is blocked (403).
      defaultAction: props.isPublic ? { allow: {} } : { block: {} },
      rules,
      visibilityConfig: visibility('WordPressValkeyWebAcl'),
    });
    this.webAclArn = acl.attrArn;

    const wafLogs = new logs.LogGroup(this, 'WafLogs', {
      logGroupName: `aws-waf-logs-wordpress-valkey-${this.account}`,
      retention: logs.RetentionDays.THREE_MONTHS,
      removalPolicy: RemovalPolicy.DESTROY,
    });
    new wafv2.CfnLoggingConfiguration(this, 'WafLogging', {
      resourceArn: acl.attrArn,
      logDestinationConfigs: [this.formatArn({
        service: 'logs', resource: 'log-group', resourceName: wafLogs.logGroupName, arnFormat: ArnFormat.COLON_RESOURCE_NAME,
      })],
      redactedFields: [{ singleHeader: { Name: 'cookie' } }, { singleHeader: { Name: 'authorization' } }],
    });
  }
}
