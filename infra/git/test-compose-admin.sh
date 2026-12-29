#!/bin/sh
# 使用随机项目、独立网络和空卷，不映射宿主机端口。
set -eu
cd "$(dirname "$0")/../compose"
project="gitea-admin-test-$(date +%s)-$$"
unset GITEA_ADMIN_PASSWORD GITEA_ADMIN_USERNAME

test_compose() {
    docker compose --env-file /dev/null -p "$project" -f compose.yml -f - "$@" <<EOF
services:
  git:
    container_name: $project
    ports: !override []
    restart: "no"
networks:
  default: !override {}
volumes:
  gitea-data: !override {}
EOF
}

check_login() {
    auth=$(printf '%s:%s' "$1" "$2" | base64)
    user=$(docker exec "$project" wget -qO- --header "Authorization: Basic $auth" \
        http://127.0.0.1:3000/api/v1/user)
    printf '%s\n' "$user" | grep -q "\"is_admin\":$3"
}

trap 'test_compose down -v' EXIT
test_compose up -d --wait --wait-timeout 60 git
check_login agent-admin 1231 true

# 四位密码的例外仅适用于初始化，不应改变正常改密规则。
if error=$(docker exec "$project" gitea admin user change-password --username agent-admin --password 4321 2>&1); then
    echo "Gitea 的常规密码长度限制已失效" >&2
    exit 1
fi
printf '%s\n' "$error" | grep -q 'password is not long enough'
docker exec "$project" gitea admin user change-password --username agent-admin \
    --password Changed-for-test-2026 --must-change-password=false
test_compose up -d --force-recreate --wait --wait-timeout 60 git
check_login agent-admin Changed-for-test-2026 true

# 非空数据库也要能按配置补建缺失的账号。
export GITEA_ADMIN_USERNAME=agent-admin-extra GITEA_ADMIN_PASSWORD='Override for $test'
test_compose up -d --wait --wait-timeout 60 git
check_login agent-admin-extra 'Override for $test' true

# 同名普通用户也应跳过，不能覆盖密码或提升权限。
docker exec "$project" gitea admin user create --username Local-Reader --email reader@example.invalid \
    --password Reader-for-test-2026 --must-change-password=false
export GITEA_ADMIN_USERNAME=local-reader
test_compose up -d --wait --wait-timeout 60 git
check_login Local-Reader Reader-for-test-2026 false
echo "PASS：空卷创建管理员，重建后保留已有账号的密码和权限。"
