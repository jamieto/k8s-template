# ============================================
# BROKER.PY CODE CHANGES FOR FLAT DOMAIN STRUCTURE
# ============================================
# This file shows the required changes to broker.py to support
# the flat subdomain structure: {deployment_id}-{session_id}.{master_domain}
#
# Example URLs:
#   Deployment:  https://aiplatform-a1b2c3d4.sapay.me
#   Session:     https://aiplatform-a1b2c3d4-sess-xyz123.sapay.me
# ============================================

# --------------------------------------------
# 1. NEW ENVIRONMENT VARIABLES
# --------------------------------------------
# Add these at the top with other env vars:

DEPLOYMENT_ID = os.getenv("DEPLOYMENT_ID", "main")  # e.g., "aiplatform-a1b2c3d4"
BASE_DOMAIN = os.getenv("BASE_DOMAIN", "sapay.me")  # Master domain

# --------------------------------------------
# 2. UPDATED create_session() FUNCTION
# --------------------------------------------
# Change how session_domain is constructed:

# BEFORE (nested subdomain - doesn't work with single wildcard):
# base_domain = os.getenv("BASE_DOMAIN", "sapay.me")
# session_domain = f"{session_id}.{base_domain}"

# AFTER (flat subdomain - works with *.sapay.me wildcard):
@app.post("/sessions", response_model=SessionResponse, status_code=201, tags=["Sessions"])
def create_session(
    request: SessionCreateRequest,
    token: str = Header(None, alias="X-Broker-Token")
):
    verify_token(token)
    
    session_id = request.session_id
    chat_id = request.chat_id
    user_id = request.user_id
    agent_id = request.agent_id
    agent_image = request.agent_image

    # NEW: Flat subdomain structure
    # Format: {deployment_id}-{session_id}.{base_domain}
    session_domain = f"{DEPLOYMENT_ID}-{session_id}.{BASE_DOMAIN}"
    
    logger.info(f"Creating session: {session_id} at domain: {session_domain}")
    
    # ... rest of the function stays the same ...
    
    # Update response URLs
    return SessionResponse(
        session_id=session_id,
        chat_id=chat_id,
        user_id=str(user_id),
        agent_id=str(agent_id),
        pod_name=pod_name,
        service_name=service_name,
        status="active",
        created_at=created_at,
        vnc_url=f"https://{session_domain}/vnc.html",
        api_url=f"https://{session_domain}/api",
        app_url=f"https://{session_domain}/webapp"
    )


# --------------------------------------------
# 3. UPDATED INGRESS CREATION
# --------------------------------------------
# The Ingress host also uses the flat domain:

    # Ingress for VNC (example)
    ingress_vnc = client.V1Ingress(
        metadata=client.V1ObjectMeta(
            name=f"session-{session_id}-vnc",
            labels={"app": "agent-session", "sessionId": session_id},
            namespace=NAMESPACE,
            annotations={
                "nginx.ingress.kubernetes.io/proxy-read-timeout": "3600",
                "nginx.ingress.kubernetes.io/proxy-send-timeout": "3600",
                "nginx.ingress.kubernetes.io/proxy-http-version": "1.1",
                "nginx.ingress.kubernetes.io/websocket-services": service_name,
                "cert-manager.io/cluster-issuer": "letsencrypt-dns"
            }
        ),
        spec=client.V1IngressSpec(
            ingress_class_name="nginx",
            tls=[
                client.V1IngressTLS(
                    hosts=[session_domain],  # Now: aiplatform-a1b2c3d4-sess-xyz.sapay.me
                    secret_name=TLS_SECRET_NAME  # Uses platform-wide wildcard cert
                )
            ],
            rules=[
                client.V1IngressRule(
                    host=session_domain,  # Flat domain
                    http=client.V1HTTPIngressRuleValue(
                        paths=[
                            client.V1HTTPIngressPath(
                                path="/",
                                path_type="Prefix",
                                backend=client.V1IngressBackend(
                                    service=client.V1IngressServiceBackend(
                                        name=service_name,
                                        port=client.V1ServiceBackendPort(number=6080)
                                    )
                                )
                            )
                        ]
                    )
                )
            ]
        )
    )


# --------------------------------------------
# 4. UPDATED POD ENVIRONMENT VARIABLES
# --------------------------------------------
# Pass the deployment ID and base domain to agent pods:

    env_vars = [
        # ... existing env vars ...
        
        # ADD THESE:
        client.V1EnvVar(
            name="DEPLOYMENT_ID",
            value=DEPLOYMENT_ID
        ),
        client.V1EnvVar(
            name="BASE_DOMAIN",
            value=BASE_DOMAIN
        ),
        client.V1EnvVar(
            name="PUBLIC_URL",
            value=f"https://{session_domain}"  # Full flat domain
        ),
        client.V1EnvVar(
            name="APP_URL",
            value=f"https://{session_domain}/webapp"
        ),
        
        # ... rest of env vars ...
    ]


# --------------------------------------------
# 5. OPTIONAL: DNS RECORD CREATION
# --------------------------------------------
# If using Route53 and each session needs its own DNS record
# (only needed if NOT using wildcard DNS):
#
# Note: With wildcard DNS (*.sapay.me -> LB), you don't need this.
# The ingress controller handles routing based on Host header.
#
# But if you want explicit DNS records per session:

import boto3

def create_session_dns_record(session_domain: str, lb_hostname: str):
    """
    Create DNS record for a session.
    Only needed if NOT using wildcard DNS.
    """
    route53 = boto3.client('route53')
    
    hosted_zone_id = os.getenv("HOSTED_ZONE_ID")
    
    route53.change_resource_record_sets(
        HostedZoneId=hosted_zone_id,
        ChangeBatch={
            'Changes': [{
                'Action': 'UPSERT',
                'ResourceRecordSet': {
                    'Name': session_domain,
                    'Type': 'CNAME',
                    'TTL': 60,
                    'ResourceRecords': [{'Value': lb_hostname}]
                }
            }]
        }
    )

def delete_session_dns_record(session_domain: str, lb_hostname: str):
    """Delete DNS record when session is deleted."""
    route53 = boto3.client('route53')
    
    hosted_zone_id = os.getenv("HOSTED_ZONE_ID")
    
    try:
        route53.change_resource_record_sets(
            HostedZoneId=hosted_zone_id,
            ChangeBatch={
                'Changes': [{
                    'Action': 'DELETE',
                    'ResourceRecordSet': {
                        'Name': session_domain,
                        'Type': 'CNAME',
                        'TTL': 60,
                        'ResourceRecords': [{'Value': lb_hostname}]
                    }
                }]
            }
        )
    except Exception as e:
        logger.warning(f"Failed to delete DNS record: {e}")


# --------------------------------------------
# 6. FULL EXAMPLE: UPDATED ENVIRONMENT CONFIG
# --------------------------------------------
# In the Kubernetes deployment, set these env vars:

"""
env:
- name: DEPLOYMENT_ID
  value: "aiplatform-a1b2c3d4"
- name: BASE_DOMAIN
  value: "sapay.me"
- name: TLS_SECRET_NAME
  value: "wildcard-tls-cert"
- name: HOSTED_ZONE_ID        # Only if creating per-session DNS records
  value: "Z01619062EGLK13E9IWCL"
"""


# --------------------------------------------
# SUMMARY OF URL STRUCTURE
# --------------------------------------------
"""
Master Domain: sapay.me
Wildcard Cert: *.sapay.me (covers ALL subdomains at one level)

Deployment A (DEPLOYMENT_ID = "aiplatform-a1b2c3d4"):
  Main URL:     https://aiplatform-a1b2c3d4.sapay.me
  Session 1:    https://aiplatform-a1b2c3d4-sess-001.sapay.me
  Session 2:    https://aiplatform-a1b2c3d4-sess-002.sapay.me

Deployment B (DEPLOYMENT_ID = "aiplatform-e5f6g7h8"):
  Main URL:     https://aiplatform-e5f6g7h8.sapay.me
  Session 1:    https://aiplatform-e5f6g7h8-sess-xyz.sapay.me

All covered by ONE wildcard certificate: *.sapay.me
"""
