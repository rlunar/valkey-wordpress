import * as fs from 'fs';
import * as path from 'path';
import { CfnOutput, Duration, RemovalPolicy, Stack, StackProps, Validations } from 'aws-cdk-lib';
import * as backup from 'aws-cdk-lib/aws-backup';
import * as cloudfront from 'aws-cdk-lib/aws-cloudfront';
import * as origins from 'aws-cdk-lib/aws-cloudfront-origins';
import * as ec2 from 'aws-cdk-lib/aws-ec2';
import * as elbv2 from 'aws-cdk-lib/aws-elasticloadbalancingv2';
import * as elbv2Targets from 'aws-cdk-lib/aws-elasticloadbalancingv2-targets';
import { DockerImageAsset, Platform } from 'aws-cdk-lib/aws-ecr-assets';
import * as iam from 'aws-cdk-lib/aws-iam';
import * as kms from 'aws-cdk-lib/aws-kms';
import * as logs from 'aws-cdk-lib/aws-logs';
import * as s3 from 'aws-cdk-lib/aws-s3';
import { Asset } from 'aws-cdk-lib/aws-s3-assets';
import * as secretsmanager from 'aws-cdk-lib/aws-secretsmanager';
import * as ssm from 'aws-cdk-lib/aws-ssm';
import * as cr from 'aws-cdk-lib/custom-resources';
import { Construct } from 'constructs';

export interface WordPressStackProps extends StackProps {
  readonly webAclArn: string;
  readonly adminEmail: string;
  readonly hostInstanceType: string;
  /**
   * AMI for the nodes. Pinned so a new Amazon Linux release never replaces all three nodes on a
   * routine deploy (the fixed private IPs make a simultaneous replacement fail). Unset: latest AL2023.
   */
  readonly hostAmi?: string;
  /** Replacement count per zone slot, e.g. { c: 1 }. Bumping one replaces that node only. */
  readonly nodeGenerations?: Partial<Record<'a' | 'b' | 'c', number>>;
}

const WEB_PORT = 8080; // ServiceLB port on every node; port 80 is never opened
// Read by name (not Ref) on the nodes. The boot config holds only values that exist before the
// instances (fixed node IPs, script asset, pins), so every node boots with the current one.
// The app config (site URL, images, secret ARNs) is read later, by wpv-apply.
const BOOT_PARAM_NAME = '/wordpress-valkey/boot-config';
const CONFIG_PARAM_NAME = '/wordpress-valkey/deploy-config';
const SLOTS = ['a', 'b', 'c'] as const;

// Pinned and checksum-verified on the host (infra/assets/k3s-host.sh).
const K3S = {
  version: 'v1.37.2+k3s1',
  sha256: 'a779ccf1e5e2e33a62f5a29c2f1c0bbf99431e100579d4c10f0aa0742a6aa84b',          // k3s-arm64
  installSha256: 'ed01f89fd977bf20ac1516bbebf8370bf3ddbaa55dac8aba610956a4c78cc00b',   // install.sh at the tag
};
const ECR_CREDENTIAL_PROVIDER = {
  version: 'v1.37.0',
  sha256: 'dd4748d167b0167cd4a66779dbbe4964e17a29a076aaa3d2b63cfc36ae84b52c',          // linux/arm64
};

export class WordPressStack extends Stack {
  constructor(scope: Construct, id: string, props: WordPressStackProps) {
    super(scope, id, props);

    const key = new kms.Key(this, 'Key', {
      enableKeyRotation: true,
      description: 'WordPress + Valkey: EBS, secrets, logs, backups',
      removalPolicy: RemovalPolicy.RETAIN,
    });
    key.grantEncryptDecrypt(new iam.ServicePrincipal(`logs.${this.region}.amazonaws.com`));

    // ---------- Network: public subnets hold only the NAT gateway ----------
    // Three AZs. Subnet CIDRs are allocated per group in AZ order, so the third AZ only adds
    // subnets (10.0.2.0/24, 10.0.12.0/22); the existing ones keep their CIDRs.
    const vpc = new ec2.Vpc(this, 'Vpc', {
      maxAzs: 3,
      natGateways: 1,
      subnetConfiguration: [
        { name: 'public', subnetType: ec2.SubnetType.PUBLIC, cidrMask: 24, mapPublicIpOnLaunch: false },
        { name: 'app', subnetType: ec2.SubnetType.PRIVATE_WITH_EGRESS, cidrMask: 22 },
      ],
      restrictDefaultSecurityGroup: true,
      gatewayEndpoints: { S3: { service: ec2.GatewayVpcEndpointAwsService.S3 } },
    });
    // Flow logs go to a KMS-encrypted log group; the delivery role needs the key as well.
    const flowLogRole = new iam.Role(this, 'FlowLogRole', { assumedBy: new iam.ServicePrincipal('vpc-flow-logs.amazonaws.com') });
    key.grant(flowLogRole, 'kms:GenerateDataKey*', 'kms:Encrypt', 'kms:Decrypt', 'kms:DescribeKey');
    const flowLogGroup = new logs.LogGroup(this, 'FlowLogGroup', {
      retention: logs.RetentionDays.ONE_MONTH, encryptionKey: key, removalPolicy: RemovalPolicy.DESTROY,
    });
    vpc.addFlowLog('FlowLogs', { destination: ec2.FlowLogDestination.toCloudWatchLogs(flowLogGroup, flowLogRole) });

    // Ingress is added below: 8080 from the CloudFront VPC origin service group only.
    const hostSg = new ec2.SecurityGroup(this, 'HostSg', {
      vpc, allowAllOutbound: true, description: 'k3s nodes: NLB on 8080 only; egress for image pulls and AWS APIs',
    });
    const nlbSg = new ec2.SecurityGroup(this, 'NlbSg', {
      vpc, allowAllOutbound: false, description: 'Internal NLB: CloudFront VPC origin on 8080 only',
    });
    nlbSg.addEgressRule(hostSg, ec2.Port.tcp(WEB_PORT), 'to the k3s nodes');
    hostSg.addIngressRule(nlbSg, ec2.Port.tcp(WEB_PORT), 'WordPress from the internal NLB (traffic and health checks)');

    // ---------- Secrets (generated; never in code, templates or user data) ----------
    const newSecret = (sid: string, description: string, length: number, template?: object, field?: string) =>
      new secretsmanager.Secret(this, sid, {
        description,
        encryptionKey: key,
        generateSecretString: template
          ? { secretStringTemplate: JSON.stringify(template), generateStringKey: field!, passwordLength: length, excludePunctuation: true }
          : { passwordLength: length, excludePunctuation: true },
      });
    const dbSecret = newSecret('DbCredentials', 'MariaDB wordpress user', 32, { username: 'wordpress' }, 'password');
    const dbRootSecret = newSecret('DbRootPassword', 'MariaDB root password', 32);
    const valkeyPassword = newSecret('ValkeyPassword', 'Valkey requirepass', 64);
    const saltSeed = newSecret('SaltSeed', 'Seed for WordPress keys and salts', 64);
    const adminPassword = newSecret('AdminPassword', 'WordPress admin password (user "admin")', 32);
    const rustfsRoot = newSecret('RustfsRoot', 'RustFS root user (access key wpvadmin)', 40);
    const rustfsWriter = newSecret('RustfsWriter', 'RustFS user wordpress-writer (uploads and static assets)', 40);
    const rustfsReader = newSecret('RustfsReader', 'RustFS user wordpress-reader (read-only, OpenResty)', 40);
    const secrets = [dbSecret, dbRootSecret, valkeyPassword, saltSeed, adminPassword, rustfsRoot, rustfsWriter, rustfsReader];

    // ---------- Images (ECR), manifests and host scripts (S3), built and uploaded by CDK ----------
    // Build context: the lab root, narrowed by its .dockerignore to docker/ and the plugin.
    const contextDir = path.join(__dirname, '..', '..');
    const image = (sid: string, target: string) => new DockerImageAsset(this, sid, {
      directory: contextDir, file: 'docker/aws/Dockerfile', target, platform: Platform.LINUX_ARM64,
    });
    const phpImage = image('PhpImage', 'php');
    const webImage = image('WebImage', 'web');
    // k8s/local/ is the k3s lab (gitignored .env and .secrets/); never ship it to the asset bucket or nodes.
    const manifests = new Asset(this, 'Manifests', {
      path: path.join(__dirname, '..', '..', 'k8s'),
      exclude: ['local/**', 'local/.*', '**/.env', '**/.env.*', '**/.secrets', '**/.secrets/**'],
    });
    const scripts = new Asset(this, 'HostScripts', { path: path.join(__dirname, '..', 'assets') });

    // Shared k3s join token (all three servers).
    const k3sToken = new secretsmanager.Secret(this, 'K3sToken', {
      description: 'k3s cluster token (all servers)',
      encryptionKey: key,
      generateSecretString: { passwordLength: 48, excludePunctuation: true },
    });

    // Node-to-node traffic, only between the three nodes: API and supervisor, embedded etcd, kubelet,
    // and flannel over WireGuard (pod traffic between zones is encrypted).
    hostSg.addIngressRule(hostSg, ec2.Port.tcp(6443), 'k3s API and supervisor between servers');
    hostSg.addIngressRule(hostSg, ec2.Port.tcpRange(2379, 2380), 'embedded etcd between servers');
    hostSg.addIngressRule(hostSg, ec2.Port.tcp(10250), 'kubelet between nodes');
    hostSg.addIngressRule(hostSg, ec2.Port.udp(51820), 'flannel WireGuard between nodes');

    // Fixed private IPs, so peers can be named before the instances exist: address 10 + generation of
    // each app subnet. A replacement (generation + 1) is created before the old instance is deleted,
    // so it needs its own address; peers use the list only to find a running member to join.
    const nodeSubnets = vpc.privateSubnets.slice(0, 3);
    const generation = (slot: string) => props.nodeGenerations?.[slot as 'a' | 'b' | 'c'] ?? 0;
    const nodeIp = (subnet: ec2.ISubnet, slot: string) => {
      const [a, b, c, d] = subnet.ipv4CidrBlock.split('/')[0].split('.').map(Number);
      return `${a}.${b}.${c}.${d + 10 + generation(slot)}`;
    };
    const nodeIps = nodeSubnets.map((subnet, i) => nodeIp(subnet, SLOTS[i]));

    const bootParam = new ssm.StringParameter(this, 'BootConfig', {
      parameterName: BOOT_PARAM_NAME,
      description: 'Values the k3s nodes need at boot (no secret values, only ARNs)',
      stringValue: Stack.of(this).toJsonString({
        scriptsBucket: scripts.s3BucketName,
        scriptsKey: scripts.s3ObjectKey,
        tokenSecretArn: k3sToken.secretArn,
        nodeIps: nodeIps.join(','),
        k3sVersion: K3S.version,
        k3sSha256: K3S.sha256,
        k3sInstallSha256: K3S.installSha256,
        ecrcpVersion: ECR_CREDENTIAL_PROVIDER.version,
        ecrcpSha256: ECR_CREDENTIAL_PROVIDER.sha256,
      }),
    });

    const configParam = new ssm.StringParameter(this, 'DeployConfig', {
      parameterName: CONFIG_PARAM_NAME,
      description: 'Values the k3s hosts need (no secret values, only ARNs)',
      stringValue: 'pending', // replaced below once the distribution exists
    });
    const readConfig = new iam.PolicyStatement({
      actions: ['ssm:GetParameter'],
      resources: [BOOT_PARAM_NAME, CONFIG_PARAM_NAME].map((n) =>
        this.formatArn({ service: 'ssm', resource: 'parameter', resourceName: n.slice(1) })),
    });

    const metadataTemplate = new ec2.CfnLaunchTemplate(this, 'K3sHostMetadata', {
      launchTemplateData: {
        // IMDSv2 only, hop limit 1: pods (one network hop further) cannot reach the instance
        // metadata service, so only host processes get the instance role. AL2023 defaults to 2.
        metadataOptions: { httpEndpoint: 'enabled', httpTokens: 'required', httpPutResponseHopLimit: 1, instanceMetadataTags: 'disabled' },
      },
    });

    // Static user data: writes /etc/wpv.env and wpv-boot, which fetches the current scripts from S3
    // on every boot and on `deploy.sh apply`. Script changes therefore never replace an instance.
    const bootUserData = (env: Record<string, string>) => {
      const ud = ec2.UserData.forLinux();
      ud.addCommands(
        'set -euo pipefail',
        'cat > /etc/wpv.env <<EOF',
        ...Object.entries(env).map(([k, v]) => `${k}=${v}`),
        'EOF',
        "cat > /usr/local/sbin/wpv-boot <<'WPV_BOOT'",
        fs.readFileSync(path.join(__dirname, '..', 'assets', 'wpv-boot.sh'), 'utf8'),
        'WPV_BOOT',
        'chmod 0700 /usr/local/sbin/wpv-boot',
        "cat > /etc/systemd/system/wpv-host.service <<'UNIT'",
        '[Unit]',
        'Description=WordPress k3s host',
        'After=network-online.target',
        'Wants=network-online.target',
        '[Service]',
        'Type=oneshot',
        'RemainAfterExit=yes',
        'TimeoutStartSec=45min',
        'ExecStart=/usr/local/sbin/wpv-boot',
        '[Install]',
        'WantedBy=multi-user.target',
        'UNIT',
        'systemctl daemon-reload',
        'systemctl enable wpv-host.service',
        'systemctl start --no-block wpv-host.service',
      );
      return ud;
    };
    // ---------- Three k3s servers (embedded etcd), one per AZ ----------
    // Every node runs a share of everything: WordPress, a Galera member, a RustFS drive and one
    // Valkey node of each shard. State lives on the node's data volume and is replicated across the
    // zones, so a replaced node is rebuilt from its peers (the volume goes with the instance).
    const nodeRole = new iam.Role(this, 'NodeRole', {
      assumedBy: new iam.ServicePrincipal('ec2.amazonaws.com'),
      managedPolicies: [iam.ManagedPolicy.fromAwsManagedPolicyName('AmazonSSMManagedInstanceCore')],
    });
    for (const s of secrets) s.grantRead(nodeRole);   // wpv-apply runs on whichever node deploy.sh picks
    k3sToken.grantRead(nodeRole);
    phpImage.repository.grantPull(nodeRole);
    webImage.repository.grantPull(nodeRole);
    scripts.grantRead(nodeRole);
    manifests.grantRead(nodeRole);
    nodeRole.addToPolicy(readConfig);

    const nodes = SLOTS.map((slot, i) => {
      const instance = new ec2.Instance(this, `K3sNode${slot.toUpperCase()}`, {
        vpc,
        vpcSubnets: { subnets: [nodeSubnets[i]] },
        privateIpAddress: nodeIps[i],
        instanceType: new ec2.InstanceType(props.hostInstanceType),
        machineImage: props.hostAmi
          ? ec2.MachineImage.genericLinux({ [this.region]: props.hostAmi })
          : ec2.MachineImage.latestAmazonLinux2023({ cpuType: ec2.AmazonLinuxCpuType.ARM_64 }),
        securityGroup: hostSg,
        role: nodeRole,
        // GEN only appears from the first replacement on, so generation 0 keeps the original user data.
        userData: bootUserData({
          NODE: slot, REGION: this.region, BOOT_PARAM: BOOT_PARAM_NAME, CONFIG_PARAM: CONFIG_PARAM_NAME,
          ...(generation(slot) > 0 ? { GEN: String(generation(slot)) } : {}),
        }),
        userDataCausesReplacement: true,
        detailedMonitoring: true,
        associatePublicIpAddress: false,
        ssmSessionPermissions: false,
        blockDevices: [
          { deviceName: '/dev/xvda', volume: ec2.BlockDeviceVolume.ebs(30, { volumeType: ec2.EbsDeviceVolumeType.GP3, encrypted: true, kmsKey: key }) },
          // /data: local-path volumes (Galera member, RustFS drive). Replicated across zones.
          { deviceName: '/dev/sdf', volume: ec2.BlockDeviceVolume.ebs(40, { volumeType: ec2.EbsDeviceVolumeType.GP3, encrypted: true, kmsKey: key, deleteOnTermination: true }) },
        ],
      });
      (instance.node.defaultChild as ec2.CfnInstance).launchTemplate = {
        launchTemplateId: metadataTemplate.ref,
        version: metadataTemplate.attrLatestVersionNumber,
      };
      instance.node.addDependency(bootParam);   // boot always reads the current boot config
      Validations.of(instance).acknowledge({ id: 'AwsSolutions-EC29', reason: 'Replaceable node; its data is replicated to the other two zones.' });
      return instance;
    });

    // Daily backups of the three nodes (root and data volumes), kept 35 days.
    const vault = new backup.BackupVault(this, 'BackupVault', { encryptionKey: key, removalPolicy: RemovalPolicy.RETAIN });
    const plan = backup.BackupPlan.daily35DayRetention(this, 'BackupPlan', vault);
    plan.addSelection('K3sNodes', { resources: nodes.map((n) => backup.BackupResource.fromEc2Instance(n)) });

    // ---------- Internal NLB across the three zones ----------
    // Cross-zone off: each zone's NLB node sends to the WordPress node in its zone. The Service uses
    // externalTrafficPolicy Local, so the health check fails on a node whose WordPress pod is not ready.
    const nlb = new elbv2.NetworkLoadBalancer(this, 'Nlb', {
      vpc,
      internetFacing: false,
      vpcSubnets: { subnets: nodeSubnets },
      securityGroups: [nlbSg],
      crossZoneEnabled: false,
    });
    nlb.addListener('Http', { port: WEB_PORT, protocol: elbv2.Protocol.TCP }).addTargets('Nodes', {
      port: WEB_PORT,
      protocol: elbv2.Protocol.TCP,
      targets: nodes.map((n) => new elbv2Targets.InstanceTarget(n, WEB_PORT)),
      healthCheck: { protocol: elbv2.Protocol.HTTP, path: '/healthz', port: String(WEB_PORT), interval: Duration.seconds(10), healthyThresholdCount: 2, unhealthyThresholdCount: 2 },
      deregistrationDelay: Duration.seconds(30),
    });

    // ---------- Private S3 bucket for CloudFront access logs ----------
    const logBucket = new s3.Bucket(this, 'AccessLogs', {
      blockPublicAccess: s3.BlockPublicAccess.BLOCK_ALL,
      encryption: s3.BucketEncryption.S3_MANAGED,
      enforceSSL: true,
      minimumTLSVersion: 1.2,
      versioned: true,
      objectOwnership: s3.ObjectOwnership.BUCKET_OWNER_PREFERRED, // CloudFront standard logs use ACL delivery
      lifecycleRules: [{ expiration: Duration.days(90), noncurrentVersionExpiration: Duration.days(7) }],
      removalPolicy: RemovalPolicy.RETAIN,
    });

    // ---------- CloudFront -> VPC origin -> internal NLB -> k3s nodes :8080 ----------
    const securityHeaders = new cloudfront.ResponseHeadersPolicy(this, 'SecurityHeaders', {
      securityHeadersBehavior: {
        strictTransportSecurity: { accessControlMaxAge: Duration.days(365), includeSubdomains: true, preload: false, override: true },
        contentTypeOptions: { override: true },
        frameOptions: { frameOption: cloudfront.HeadersFrameOption.SAMEORIGIN, override: true },
        referrerPolicy: { referrerPolicy: cloudfront.HeadersReferrerPolicy.STRICT_ORIGIN_WHEN_CROSS_ORIGIN, override: true },
        xssProtection: { protection: true, modeBlock: true, override: true },
        // WordPress admin needs inline scripts; this CSP blocks framing, plugins and mixed content.
        contentSecurityPolicy: { contentSecurityPolicy: "upgrade-insecure-requests; frame-ancestors 'self'; object-src 'none'; base-uri 'self'", override: true },
      },
      removeHeaders: ['X-Powered-By', 'Server'],
    });

    // CloudFront reaches the internal NLB through a VPC origin (no public endpoint anywhere).
    const nlbVpcOrigin = new cloudfront.VpcOrigin(this, 'NlbVpcOrigin', {
      endpoint: cloudfront.VpcOriginEndpoint.networkLoadBalancer(nlb),
      protocolPolicy: cloudfront.OriginProtocolPolicy.HTTP_ONLY,
      httpPort: WEB_PORT,
    });
    const origin = origins.VpcOrigin.withVpcOrigin(nlbVpcOrigin);
    const staticBehavior: cloudfront.BehaviorOptions = {
      origin,
      viewerProtocolPolicy: cloudfront.ViewerProtocolPolicy.HTTPS_ONLY,
      cachePolicy: cloudfront.CachePolicy.CACHING_OPTIMIZED,
      allowedMethods: cloudfront.AllowedMethods.ALLOW_GET_HEAD,
      responseHeadersPolicy: securityHeaders,
      compress: true,
    };

    const distribution = new cloudfront.Distribution(this, 'Distribution', {
      comment: 'WordPress + Valkey',
      webAclId: props.webAclArn,
      httpVersion: cloudfront.HttpVersion.HTTP2_AND_3,
      priceClass: cloudfront.PriceClass.PRICE_CLASS_100,
      enableLogging: true,
      logBucket,
      logFilePrefix: 'cloudfront/',
      defaultBehavior: {
        origin,
        // HTTPS only: plain-HTTP requests get 403, never a redirect or content.
        viewerProtocolPolicy: cloudfront.ViewerProtocolPolicy.HTTPS_ONLY,
        cachePolicy: cloudfront.CachePolicy.CACHING_DISABLED,
        originRequestPolicy: cloudfront.OriginRequestPolicy.ALL_VIEWER_AND_CLOUDFRONT_2022,
        allowedMethods: cloudfront.AllowedMethods.ALLOW_ALL,
        responseHeadersPolicy: securityHeaders,
        compress: true,
      },
      additionalBehaviors: {
        '/wp-includes/*': staticBehavior,
        '/wp-content/themes/*': staticBehavior,
        '/wp-content/plugins/*': staticBehavior,
        '/wp-content/uploads/*': staticBehavior,
      },
    });
    const siteUrl = `https://${distribution.distributionDomainName}`;

    (configParam.node.defaultChild as ssm.CfnParameter).value = Stack.of(this).toJsonString({
      siteUrl,
      adminEmail: props.adminEmail,
      phpImage: phpImage.imageUri,
      webImage: webImage.imageUri,
      manifestsBucket: manifests.s3BucketName,
      manifestsKey: manifests.s3ObjectKey,
      dbSecretArn: dbSecret.secretArn,
      rootSecretArn: dbRootSecret.secretArn,
      valkeySecretArn: valkeyPassword.secretArn,
      saltSecretArn: saltSeed.secretArn,
      adminSecretArn: adminPassword.secretArn,
      rustfsRootSecretArn: rustfsRoot.secretArn,
      rustfsWriterSecretArn: rustfsWriter.secretArn,
      rustfsReaderSecretArn: rustfsReader.secretArn,
    });

    // Only the CloudFront VPC origin service security group may reach the NLB.
    // CloudFront creates that group with the first VPC origin in the VPC; look it up after the distribution.
    const vpcOriginSg = new cr.AwsCustomResource(this, 'VpcOriginSgLookup', {
      onUpdate: {
        service: 'EC2',
        action: 'describeSecurityGroups',
        parameters: {
          Filters: [
            { Name: 'vpc-id', Values: [vpc.vpcId] },
            { Name: 'group-name', Values: ['CloudFront-VPCOrigins-Service-SG'] },
          ],
        },
        physicalResourceId: cr.PhysicalResourceId.of(`CloudFront-VPCOrigins-Service-SG-${vpc.vpcId}`),
        outputPaths: ['SecurityGroups.0.GroupId'],
      },
      policy: cr.AwsCustomResourcePolicy.fromSdkCalls({ resources: cr.AwsCustomResourcePolicy.ANY_RESOURCE }),
      installLatestAwsSdk: false,
    });
    vpcOriginSg.node.addDependency(distribution);
    new ec2.CfnSecurityGroupIngress(this, 'NlbFromVpcOrigin', {
      groupId: nlbSg.securityGroupId,
      sourceSecurityGroupId: vpcOriginSg.getResponseField('SecurityGroups.0.GroupId'),
      ipProtocol: 'tcp',
      fromPort: WEB_PORT,
      toPort: WEB_PORT,
      description: 'CloudFront VPC origin only',
    });

    new CfnOutput(this, 'SiteUrl', { value: siteUrl });
    new CfnOutput(this, 'AdminLoginUrl', { value: `${siteUrl}/wp-login.php` });
    new CfnOutput(this, 'AdminPasswordSecret', { value: adminPassword.secretArn });
    nodes.forEach((n, i) => new CfnOutput(this, `Node${SLOTS[i].toUpperCase()}Id`, {
      value: n.instanceId, description: `k3s server in zone slot ${SLOTS[i]} (${nodeIps[i]}): aws ssm start-session --target <this>`,
    }));

    for (const s of [...secrets, k3sToken]) {
      Validations.of(s).acknowledge({
        id: 'AwsSolutions-SMG4',
        reason: 'Loaded into Kubernetes Secrets by wpv-apply; rotate by updating the secret and re-running wpv-apply (./deploy.sh apply).',
      });
    }
    Validations.of(logBucket).acknowledge({ id: 'AwsSolutions-S1', reason: 'This is the access-log bucket itself.' });
    Validations.of(this).acknowledge(
      { id: 'AwsSolutions-IAM4', reason: 'AmazonSSMManagedInstanceCore for Session Manager / Run Command; AWS managed policies on CDK-provided roles.' },
      { id: 'AwsSolutions-IAM5', reason: 'ec2:DescribeSecurityGroups and ecr:GetAuthorizationToken have no resource-level permissions; CDK asset grants use scoped wildcards.' },
      { id: 'AwsSolutions-L1', reason: 'CDK-managed custom resource Lambda runtime.' },
      { id: 'AwsSolutions-CFR1', reason: 'Geo restriction is not required; access is restricted by the WAF allow list.' },
      { id: 'AwsSolutions-CFR4', reason: 'No custom domain: the default *.cloudfront.net certificate fixes the viewer TLS policy.' },
      { id: 'AwsSolutions-CFR5', reason: 'Origin hop is HTTP on 8080 to an internal NLB through a CloudFront VPC origin (private AWS network).' },
      { id: 'AwsSolutions-ELB2', reason: 'CloudFront standard logs record every request; NLB access logs only exist for TLS listeners.' },
      { id: 'AwsSolutions-EC23', reason: 'No 0.0.0.0/0 ingress exists; the finding is raised for the token-valued CloudFront VPC origin security group.' },
    );
  }
}
