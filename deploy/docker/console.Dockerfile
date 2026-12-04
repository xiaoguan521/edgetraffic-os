# 发布镜像：控制台。由 .github/workflows/release.yml 用预先编译好的二进制按架构原生构建，
# 构建上下文为发布暂存目录（console/ 下是 syedge-console 与 syedge-license-server）。
FROM ubuntu:24.04
ENV TZ=Asia/Shanghai
RUN DEBIAN_FRONTEND=noninteractive apt-get update && \
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends ca-certificates curl tzdata && \
    ln -snf /usr/share/zoneinfo/Asia/Shanghai /etc/localtime && echo Asia/Shanghai > /etc/timezone && \
    rm -rf /var/lib/apt/lists/*
COPY console/ /usr/bin/
COPY NOTICE /usr/share/doc/syedge/NOTICE
VOLUME /var/lib/syedge-console
ENV ETOS_DATA=/var/lib/syedge-console
EXPOSE 8443 9443
ENTRYPOINT ["/usr/bin/syedge-console"]
CMD ["-listen", "0.0.0.0:8443", "-grpc-listen", "0.0.0.0:9443"]
