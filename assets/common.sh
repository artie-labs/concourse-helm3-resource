#!/bin/bash
set -e

if [ -f "$source/$namespace_overwrite" ]; then
  namespace=$(cat $source/$namespace_overwrite)
elif [ -n "$namespace_overwrite" ]; then
  namespace=$namespace
fi

setup_kubernetes() {
  payload=$1
  source=$2

  mkdir -p /root/.kube
  kubeconfig_path=$(jq -r '.params.kubeconfig_path // ""' < $payload)
  absolute_kubeconfig_path="${source}/${kubeconfig_path}"
  kubeconfig=$(jq -r '.params.kubeconfig // ""' < $payload)
  if [ ! -z "$kubeconfig" ]; then
    echo "$kubeconfig" > /root/.kube/config
    chmod 600 /root/.kube/config
  elif [ -f "$absolute_kubeconfig_path" ]; then
    cp "$absolute_kubeconfig_path" "/root/.kube/config"
  else
    # Setup kubectl
    cluster_url=$(jq -r '.source.cluster_url // ""' < $payload)
    if [ -z "$cluster_url" ]; then
      echo "invalid payload (missing cluster_url)"
      exit 1
    fi
    if [[ "$cluster_url" =~ https.* ]]; then
      insecure_cluster=$(jq -r '.source.insecure_cluster // "false"' < $payload)
      cluster_ca=$(jq -r '.source.cluster_ca // ""' < $payload)
      cluster_ca_base64=$(jq -r '.source.cluster_ca_base64 // ""' < $payload)
      admin_key=$(jq -r '.source.admin_key // ""' < $payload)
      admin_cert=$(jq -r '.source.admin_cert // ""' < $payload)
      token=$(jq -r '.source.token // ""' < $payload)
      token_path=$(jq -r '.params.token_path // ""' < $payload)
      tls_server_name=$(jq -r '.source.tls_server_name // ""' < $payload)

      if [[ ! -z "$tls_server_name" ]]; then
          tls_server_name="--tls-server-name=$tls_server_name"
      fi

      if [ "$insecure_cluster" == "true" ]; then
        kubectl config set-cluster default --server=$cluster_url --insecure-skip-tls-verify=true $tls_server_name
      else
        ca_path="/root/.kube/ca.pem"
        if [[ ! -z "$cluster_ca_base64" ]]; then
          echo "$cluster_ca_base64" | base64 -d > $ca_path
        elif [[ ! -z "$cluster_ca" ]]; then
          echo "$cluster_ca" > $ca_path
        else
          echo "missing cluster_ca or cluster_ca_base64"
          exit 1
        fi
        
        kubectl config set-cluster default --server=$cluster_url --certificate-authority=$ca_path $tls_server_name
      fi

      if [ -f "$source/$token_path" ]; then
        kubectl config set-credentials admin --token=$(cat $source/$token_path)
      elif [ ! -z "$token" ]; then
        kubectl config set-credentials admin --token=$token
      else
        mkdir -p /root/.kube
        key_path="/root/.kube/key.pem"
        cert_path="/root/.kube/cert.pem"
        echo "$admin_key" | base64 -d > $key_path
        echo "$admin_cert" | base64 -d > $cert_path
        kubectl config set-credentials admin --client-certificate=$cert_path --client-key=$key_path
      fi

      kubectl config set-context default --cluster=default --user=admin
    else
      kubectl config set-cluster default --server=$cluster_url
      kubectl config set-context default --cluster=default
    fi

    kubectl config use-context default
  fi

  kubectl version
}

setup_aws_kubernetes() {
#  Need to pass in:
#  source.aws.region
#  source.aws.cluster_name
#  source.role **or** source.user
  payload=$1
  source=$2

  region=$(jq -r '.source.aws.region // ""' < $payload)
  cluster_name=$(jq -r '.source.aws.cluster_name // ""' < $payload)
  
  # only relevant to non-role based auth
  # no default value in order to support instance profile
  profile=$(jq -r '.source.aws.profile // ""' < $payload)
  profile_opt=""
  if [ -n "$profile" ]; then
    profile_opt="--profile ${profile}"
  fi

  if [ -z "$region" ] || [ -z "$cluster_name" ]; then
    echo "invalid payload for AWS EKS, please pass all required params"
    exit 1
  fi

  use_role_base_auth=$(jq -r '.source.aws|has("role")' < $payload)
  use_user_base_auth=$(jq -r '.source.aws|has("user")' < $payload)

  if [ "${use_role_base_auth}" = true ]; then
    # prioritize role based auth if both are specified.
    echo "proceed with assume-role to set up kubeconfig."
    role_arn=$(jq -r '.source.aws.role.arn // ""' < $payload)
    role_session_name=$(jq -r '.source.aws.role.session_name // ""' < $payload)
    role_external_id=$(jq -r '.source.aws.role.external_id // ""' < $payload)

    echo "role_arn=${role_arn} role_session_name=${role_session_name}"
    if [ -z "${role_arn}" ]; then
      echo "invalid role arn for AWS EKS"
      exit 1
    fi

    # Build external_id parameter if provided
    external_id_opt=""
    if [ -n "$role_external_id" ]; then
      external_id_opt="--external-id ${role_external_id}"
    fi

    # `aws eks update-kubeconfig --role-arn` only populates the `role-arn` to be used 
    # for `get-token`, and the role specified is not used for the initial describe cluster action
    # name-based discovery is limited to same account as whatever profile is being used.
    # additional functionality added to assume the same specified role in order to discover the cluster
    $(printf "env AWS_ACCESS_KEY_ID=%s AWS_SECRET_ACCESS_KEY=%s AWS_SESSION_TOKEN=%s" \
    $(aws sts assume-role \
    --role-arn ${role_arn} \
    --role-session-name ${role_session_name:-EKSAssumeRoleSession} \
    ${external_id_opt} \
    --query "Credentials.[AccessKeyId,SecretAccessKey,SessionToken]" \
    --output text)) aws eks update-kubeconfig --region ${region} --name ${cluster_name} --role-arn ${role_arn}

    # assumed role credentail will **NOT** be persisted on the disk
  elif [ "${use_user_base_auth}" = true ]; then
    echo "proceed with user credentials to set up kubeconfig."

    access_key_id=$(jq -r '.source.aws.user.access_key_id // ""' < $payload)
    secret_access_key=$(jq -r '.source.aws.user.secret_access_key // ""' < $payload)
    role_arn=$(jq -r '.source.aws.user.role_arn // ""' < $payload)
    user_external_id=$(jq -r '.source.aws.user.external_id // ""' < $payload)

    if [ -z "$access_key_id" ] || [ -z "$secret_access_key" ]; then
      echo "invalid user auth payload for AWS EKS, please pass all required params"
      exit 1
    fi

    # user credentials will be persisted on the disk under a specific profile
    # in order to call `aws eks get-token`
    mkdir -p ~/.aws
    echo "[${profile:-default}]
    aws_access_key_id=${access_key_id}
    aws_secret_access_key=${secret_access_key}
    region=${region}" > ~/.aws/credentials

    # If the role arn is provided, we will create a separate profile for the role.
    if [ -n "$role_arn" ]; then
      echo "[assume_role]
      role_arn=${role_arn}
      source_profile=${profile:-default}" >> ~/.aws/credentials

      # Add external_id to the profile if provided
      if [ -n "$user_external_id" ]; then
        echo "    external_id=${user_external_id}" >> ~/.aws/credentials
      fi

      aws eks update-kubeconfig --region ${region} --name ${cluster_name} --profile assume_role
    else
      aws eks update-kubeconfig --region ${region} --name ${cluster_name} ${profile_opt}
    fi

  else
    # defaults to use instance identity.
    echo "no role or user specified. Fallback to use identity of the instance e.g. instance profile) to set up kubeconfig"
    
    aws eks update-kubeconfig --region ${region} --name ${cluster_name} ${profile_opt}
  fi
  echo "done setting up kubeconfig for EKS"
}

setup_azure_kubernetes() {
#  Need to pass in:
#  source.azure.subscription_id
#  source.azure.resource_group
#  source.azure.cluster_name
#  source.azure.aws_identity or source.azure.service_principal (both optional)
  payload=$1
  source=$2

  subscription_id=$(jq -r '.source.azure.subscription_id // ""' < $payload)
  resource_group=$(jq -r '.source.azure.resource_group // ""' < $payload)
  cluster_name=$(jq -r '.source.azure.cluster_name // ""' < $payload)

  if [ -z "$subscription_id" ] || [ -z "$resource_group" ] || [ -z "$cluster_name" ]; then
    echo "invalid payload for Azure AKS, please pass all required params (subscription_id, resource_group, cluster_name)"
    exit 1
  fi

  use_service_principal_auth=$(jq -r '.source.azure|has("service_principal")' < $payload)

  use_aws_identity=$(jq -r '.source.azure|has("aws_identity")' < $payload)

  if [ "$use_aws_identity" = true ]; then
    sign_in_to_azure_with_aws $payload
  elif [ "${use_service_principal_auth}" = true ]; then
    echo "proceed with service principal to set up kubeconfig."
    
    tenant_id=$(jq -r '.source.azure.service_principal.tenant_id // ""' < $payload)
    client_id=$(jq -r '.source.azure.service_principal.client_id // ""' < $payload)
    client_secret=$(jq -r '.source.azure.service_principal.client_secret // ""' < $payload)

    if [ -z "$tenant_id" ] || [ -z "$client_id" ] || [ -z "$client_secret" ]; then
      echo "invalid service principal auth payload for Azure AKS, please pass all required params (tenant_id, client_id, client_secret)"
      exit 1
    fi

    echo "tenant_id=${tenant_id} client_id=${client_id}"
    
    # Login using service principal
    az login --service-principal \
      --username "${client_id}" \
      --password "${client_secret}" \
      --tenant "${tenant_id}" \
      --output none
  else
    # defaults to use managed identity
    echo "no service principal specified. Fallback to use managed identity of the instance to set up kubeconfig"
    
    # Login using managed identity (for Concourse workers running in Azure)
    az login --identity --output none
  fi

  az account set --subscription "${subscription_id}"

  # Get AKS credentials and configure kubectl
  az aks get-credentials \
    --resource-group "${resource_group}" \
    --name "${cluster_name}" \
    --overwrite-existing

  # Clusters that use Entra sign-in return a kubeconfig that runs kubelogin, which this image doesn't have, so give
  # kubectl a token instead. 6dae42f8... is the AKS API server's application ID, the same in every tenant.
  exec_command=$(kubectl config view --minify --output jsonpath='{.users[0].user.exec.command}')
  if [ "$exec_command" = kubelogin ]; then
    aks_token=$(az account get-access-token --resource 6dae42f8-4368-4678-94ff-3960e28e3630 --query accessToken --output tsv)
    kubectl config set-credentials entra-token --token="$aks_token"
    kubectl config set-context --current --user=entra-token
  fi

  echo "done setting up kubeconfig for AKS"
}

# assume_aws_role <role arn> <session name> <access key id> <secret access key>: prints the session credentials as JSON.
assume_aws_role() {
  AWS_ACCESS_KEY_ID="$3" AWS_SECRET_ACCESS_KEY="$4" aws sts assume-role \
    --region us-east-1 \
    --role-arn "$1" \
    --role-session-name "$2" \
    --query Credentials \
    --output json
}

# Signs az in with an AWS role through a federated credential, so no client secret is needed.
sign_in_to_azure_with_aws() {
  payload=$1

  tenant_id=$(jq -r '.source.azure.aws_identity.tenant_id // ""' < $payload)
  client_id=$(jq -r '.source.azure.aws_identity.client_id // ""' < $payload)
  audience=$(jq -r '.source.azure.aws_identity.audience // ""' < $payload)
  role_arn=$(jq -r '.source.azure.aws_identity.role_arn // ""' < $payload)
  role_session_name=$(jq -r '.source.azure.aws_identity.role_session_name // ""' < $payload)
  access_key_id=$(jq -r '.source.azure.aws_identity.access_key_id // ""' < $payload)
  secret_access_key=$(jq -r '.source.azure.aws_identity.secret_access_key // ""' < $payload)

  if [ -z "$tenant_id" ] || [ -z "$client_id" ] || [ -z "$audience" ] || [ -z "$role_arn" ] || [ -z "$role_session_name" ] || [ -z "$access_key_id" ] || [ -z "$secret_access_key" ]; then
    echo "invalid payload for azure.aws_identity, please pass all required params (tenant_id, client_id, audience, role_arn, role_session_name, access_key_id, secret_access_key)"
    exit 1
  fi

  echo "tenant_id=${tenant_id} client_id=${client_id} audience=${audience} role_arn=${role_arn} role_session_name=${role_session_name}"
  aws_session=$(assume_aws_role "$role_arn" "$role_session_name" "$access_key_id" "$secret_access_key")

  web_identity_token=$(aws_web_identity_token "$audience" "$aws_session")
  az login --service-principal \
    --username "$client_id" \
    --tenant "$tenant_id" \
    --federated-token "$web_identity_token" \
    --output none
}

# aws_web_identity_token <audience> <session credentials json>: prints a five-minute token that AWS signs for the role.
# Called with curl because the pinned aws-cli is older than this API.
aws_web_identity_token() {
  # The credentials go in on stdin to stay out of the process list.
  if ! response=$(jq -r '"user = \"\(.AccessKeyId):\(.SecretAccessKey)\"\nheader = \"x-amz-security-token: \(.SessionToken)\""' <<< "$2" |
    curl --config - --silent --show-error --fail-with-body --max-time 30 \
      --aws-sigv4 "aws:amz:us-east-1:sts" \
      --header "Accept: application/json" \
      --data-urlencode "Action=GetWebIdentityToken" \
      --data-urlencode "Version=2011-06-15" \
      --data-urlencode "Audience.member.1=$1" \
      --data-urlencode "SigningAlgorithm=RS256" \
      --data-urlencode "DurationSeconds=300" \
      https://sts.us-east-1.amazonaws.com/); then
    echo "failed to get a web identity token from AWS: $response" >&2
    return 1
  fi
  jq -er .GetWebIdentityTokenResponse.GetWebIdentityTokenResult.WebIdentityToken <<< "$response"
}

# Signs gcloud in with an AWS role through Workload Identity Federation, so no service account key is needed.
sign_in_to_gcp_with_aws() {
  payload=$1

  workload_identity_provider=$(jq -r '.source.gcloud_aws_identity.workload_identity_provider // ""' < $payload)
  service_account=$(jq -r '.source.gcloud_aws_identity.service_account // ""' < $payload)
  role_arn=$(jq -r '.source.gcloud_aws_identity.role_arn // ""' < $payload)
  role_session_name=$(jq -r '.source.gcloud_aws_identity.role_session_name // ""' < $payload)
  access_key_id=$(jq -r '.source.gcloud_aws_identity.access_key_id // ""' < $payload)
  secret_access_key=$(jq -r '.source.gcloud_aws_identity.secret_access_key // ""' < $payload)

  if [ -z "$workload_identity_provider" ] || [ -z "$service_account" ] || [ -z "$role_arn" ] || [ -z "$role_session_name" ] || [ -z "$access_key_id" ] || [ -z "$secret_access_key" ]; then
    echo "invalid payload for gcloud_aws_identity, please pass all required params (workload_identity_provider, service_account, role_arn, role_session_name, access_key_id, secret_access_key)"
    exit 1
  fi

  echo "role_arn=${role_arn} role_session_name=${role_session_name}"
  # Assigned on its own line so that a failure stops the script.
  aws_session=$(assume_aws_role "$role_arn" "$role_session_name" "$access_key_id" "$secret_access_key")

  # Exported because kubectl and helm call gcloud again for a token, and gcloud then reads these.
  AWS_ACCESS_KEY_ID=$(jq -r .AccessKeyId <<< "$aws_session")
  AWS_SECRET_ACCESS_KEY=$(jq -r .SecretAccessKey <<< "$aws_session")
  AWS_SESSION_TOKEN=$(jq -r .SessionToken <<< "$aws_session")
  export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
  export AWS_REGION=us-east-1

  # Holds no secret.
  jq -n --arg provider "$workload_identity_provider" --arg service_account "$service_account" '{
    type: "external_account",
    audience: ("//iam.googleapis.com/" + $provider),
    subject_token_type: "urn:ietf:params:aws:token-type:aws4_request",
    token_url: "https://sts.googleapis.com/v1/token",
    service_account_impersonation_url: ("https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/" + $service_account + ":generateAccessToken"),
    credential_source: {
      environment_id: "aws1",
      regional_cred_verification_url: "https://sts.{region}.amazonaws.com?Action=GetCallerIdentity&Version=2011-06-15"
    }
  }' > /gcloud-aws.json
  gcloud auth login --quiet --cred-file=/gcloud-aws.json
}

setup_gcp_kubernetes() {
  payload=$1
  source=$2

  gcloud_service_account_key_file=$(jq -r '.source.gcloud_service_account_key_file // ""' < $payload)
  gcloud_workload_identity_enabled=$(jq -r '.source.gcloud_workload_identity_enabled // "false"' < $payload)
  gcloud_project_name=$(jq -r '.source.gcloud_project_name // ""' < $payload)
  gcloud_k8s_cluster_name=$(jq -r '.source.gcloud_k8s_cluster_name // ""' < $payload)
  gcloud_k8s_zone=$(jq -r '.source.gcloud_k8s_zone // ""' < $payload)
  use_aws_identity=$(jq -r '.source|has("gcloud_aws_identity")' < $payload)

  if [ -z "$gcloud_project_name" ] || [ -z "$gcloud_k8s_cluster_name" ] || [ -z "$gcloud_k8s_zone" ]; then
    echo "invalid payload for gcloud auth, please pass all required params"
    exit 1
  fi

  if [ "$use_aws_identity" = true ]; then
    sign_in_to_gcp_with_aws $payload
  elif [ "$gcloud_workload_identity_enabled" == "false" ]; then
    if [ -z "$gcloud_service_account_key_file" ]; then
      echo "invalid payload for gcloud auth, please pass all required params"
      exit 1
    fi

    if [[ -f $gcloud_service_account_key_file ]]; then
      echo "service acccount $gcloud_service_account_key_file is passed as a file"
      gcloud_path="$gcloud_service_account_key_file"
    else
      echo "$gcloud_service_account_key_file" > /gcloud.json
      gcloud_path="/gcloud.json"
    fi
    
    gcloud_service_account_name=($(cat $gcloud_path | jq -r ".client_email"))
    gcloud auth activate-service-account ${gcloud_service_account_name} --key-file $gcloud_path
    gcloud config set account ${gcloud_service_account_name}
  else
      echo "Workload Identity is enabled - no need to authenticate with a private key"
  fi
  
  gcloud config set project ${gcloud_project_name}
  gcloud container clusters get-credentials ${gcloud_k8s_cluster_name} --zone ${gcloud_k8s_zone}

}

setup_helm() {
  # $1 is the name of the payload file
  # $2 is the name of the source directory
  history_max=$(jq -r '.source.helm_history_max // "10"' < $1)

  helm_bin="helm"

  $helm_bin version

  # Are there any environment variables? If so, let's iterate over and them set it.
  env_vars=$(jq -c '.source.env_vars // {}' < "$1")
  if [ "$env_vars" != "{}" ]; then
    for key in $(echo "$env_vars" | jq -r 'keys[]'); do
      value=$(echo "$env_vars" | jq -r --arg key "$key" '.[$key]')
      export "$key"="$value"
    done
  fi

  helm_setup_purge_all=$(jq -r '.source.helm_setup_purge_all // "false"' <$1)
  if [ "$helm_setup_purge_all" = "true" ]; then
    local release
    for release in $(helm ls -q --namespace $namespace )
    do
      helm uninstall "$release" --namespace $namespace
    done
  fi
}

wait_for_service_up() {
  SERVICE=$1
  TIMEOUT=$2
  if [ "$TIMEOUT" -le "0" ]; then
    echo "Service $SERVICE was not ready in time"
    exit 1
  fi
  RESULT=`kubectl get endpoints --namespace=$namespace $SERVICE -o jsonpath={.subsets[].addresses[].targetRef.name} 2> /dev/null || true`
  if [ -z "$RESULT" ]; then
    sleep 1
    wait_for_service_up $SERVICE $((--TIMEOUT))
  fi
}

setup_repos() {
  repos=$(jq -c '(try .source.repos[] catch [][])' < $1)
  plugins=$(jq -c '(try .source.plugins[] catch [][])' < $1)
  stable_repo=$(jq -r '.source.stable_repo // "false"' < $1 )
  repos_refreshed="false"

  local IFS=$'\n'

  if [ "$plugins" ]
  then
    for pl in $plugins; do
      plurl=$(echo $pl | jq -cr '.url')
      plversion=$(echo $pl | jq -cr '.version // ""')
      plverify=$(echo $pl | jq -cr 'if has("verify") then .verify else true end')
      plkeyring=$(echo $pl | jq -cr '.keyring // ""')
      plugin_args=("--verify=$plverify")
      if [ -n "$plkeyring" ] && [ "$plverify" != "false" ]; then
        # The signer's public key (armored or binary), as a URL or a file in the inputs
        keyring_path=$(mktemp)
        if [[ "$plkeyring" =~ ^https?:// ]]; then
          curl -fsSL "$plkeyring" -o "$keyring_path"
        else
          cp "$2/$plkeyring" "$keyring_path"
        fi
        plugin_args+=("--keyring" "$keyring_path")
      fi
      if [ -n "$plversion" ]; then
        plugin_args+=("--version" "$plversion")
      fi
      if [ -d $2/$plurl ]; then
        $helm_bin plugin install "${plugin_args[@]}" $2/$plurl
      else
        $helm_bin plugin install "${plugin_args[@]}" $plurl
      fi
    done
  fi

  if [ "$repos" ]
  then
    for r in $repos; do
      name=$(echo $r | jq -r '.name')
      url=$(echo $r | jq -r '.url')
      username=$(echo $r | jq -r '.username // ""')
      password=$(echo $r | jq -r '.password // ""')

      echo Installing helm repository $name $url
      if [[ -n "$username" && -n "$password" ]]; then
        $helm_bin repo add $name $url --username $username --password $password
      else
        $helm_bin repo add $name $url
      fi
    done
  fi

  if [ ! "$stable_repo" == "false" ]; then
    $helm_bin repo add stable $stable_repo
  fi

  # `repo add` downloads each index into a fresh cache, so a `repo update` here
  # (or the refresh `dependency update` does by default) fetches them all again.
  if [ "$repos" ] || [ ! "$stable_repo" == "false" ]; then
    repos_refreshed="true"
  fi
}

setup_resource() {
  tracing_enabled=$(jq -r '.source.tracing_enabled // "false"' < $1)
  if [ "$tracing_enabled" = "true" ]; then
    set -x
  fi

  digitalocean=$(jq -r '.source.digitalocean // "false"' < $1)
  do_cluster_id=$(jq -r '.source.digitalocean.cluster_id // "false"' < $1)
  do_access_token=$(jq -r '.source.digitalocean.access_token // "false"' < $1)
  gcloud_cluster_auth=$(jq -r '.source.gcloud_cluster_auth // "false"' < $1)
  aws_cluster_auth=$(jq -r '.source|has("aws")' < $1)
  azure_cluster_auth=$(jq -r '.source|has("azure")' < $1)

  if [ "$do_cluster_id" != "false" ] && [ "$do_access_token" != "false" ]; then
    echo "Initializing digitalocean..."
    setup_doctl $1 $2
  elif [ "$gcloud_cluster_auth" = "true" ]; then
    echo "Initializing kubectl access using gcloud service account file"
    setup_gcp_kubernetes $1 $2
  elif [ "$aws_cluster_auth" = "true" ]; then
      echo "Initializing kubectl access using AWS credentials"
      setup_aws_kubernetes $1 $2
  elif [ "$azure_cluster_auth" = "true" ]; then
      echo "Initializing kubectl access using Azure credentials"
      setup_azure_kubernetes $1 $2
  else
    echo "Initializing kubectl using certificates"
    setup_kubernetes $1 $2
  fi

  echo "Initializing helm..."
  setup_helm $1 $2
}

setup_doctl() {
  doctl_token=$(jq -r '.source.digitalocean.access_token // ""' < $payload)
  doctl_cluster_id=$(jq -r '.source.digitalocean.cluster_id // ""' < $payload)
  doctl auth init -t $doctl_token

  doctl kubernetes cluster kubeconfig save $doctl_cluster_id
}
