# 发布镜像：演示用边缘节点（容器模拟一台装好节点包的服务器）。
# 构建上下文为发布暂存目录：node/rootfs 是节点发布包的 rootfs，node/ 下另有演示入口脚本。
# syedge 在 Ubuntu 22.04 上编译，运行时基础镜像保持一致。
FROM ubuntu:22.04
ARG SYEDGE_PREFIX=/opt/syedge
ENV SYEDGE_PREFIX=${SYEDGE_PREFIX} \
    SYEDGE_RUN_MODE=nonroot \
    SYEDGE_MACHINE_ID_FILE=${SYEDGE_PREFIX}/agent/machine-id \
    TZ=Asia/Shanghai
RUN DEBIAN_FRONTEND=noninteractive apt-get update && \
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends libpcre2-8-0 libssl3 zlib1g sudo \
      ca-certificates curl procps libcap2-bin tzdata && \
    ln -snf /usr/share/zoneinfo/Asia/Shanghai /etc/localtime && echo Asia/Shanghai > /etc/timezone && \
    rm -rf /var/lib/apt/lists/*
RUN groupadd -r syedge && useradd -r -g syedge -s /usr/sbin/nologin syedge \
 && useradd -r -g syedge -s /usr/sbin/nologin syedge-agent
COPY node/rootfs${SYEDGE_PREFIX} ${SYEDGE_PREFIX}
COPY node/rootfs/usr/bin/syedge-agent /usr/bin/syedge-agent
COPY node/rootfs/usr/libexec/syedge/syedge-wrapper /usr/libexec/syedge/syedge-wrapper
COPY node/rootfs/etc/sudoers.d/syedge-agent /etc/sudoers.d/syedge-agent
RUN chown root:syedge /usr/libexec/syedge/syedge-wrapper && chmod 0750 /usr/libexec/syedge/syedge-wrapper && \
 setcap cap_net_bind_service=ip /usr/libexec/syedge/syedge-wrapper && \
 chmod 0440 /etc/sudoers.d/syedge-agent && \
 (visudo -c || (sed -i '/^Defaults:[^[:space:]]* !requiretty$/d' /etc/sudoers.d/syedge-agent && visudo -c)) && \
 ${SYEDGE_PREFIX}/sbin/syedge -v
COPY node/entrypoint.sh /usr/local/bin/entrypoint.sh
COPY node/systemctl /usr/local/bin/systemctl
RUN /usr/local/bin/entrypoint.sh --init-image
EXPOSE 80 443
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
