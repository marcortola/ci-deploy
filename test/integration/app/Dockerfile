# A tiny HTTP application: answers its name and the running Kamal version. HEALTH=fail builds an
# image whose health check never passes; FAIL_BUILD=1 makes the build itself fail.
FROM busybox:1.38@sha256:a46257e06c82ad85242d0d38077d0a52d9896389ca60a1a59d3463db586e5fa4
ARG FAIL_BUILD=0
ARG HEALTH=ok
RUN [ "$FAIL_BUILD" != 1 ]
RUN mkdir -p /www && if [ "$HEALTH" = ok ]; then echo ok > /www/up; fi
ENV APP_NAME=app
EXPOSE 3000
CMD ["sh", "-c", "echo \"$APP_NAME $KAMAL_VERSION\" > /www/index.html && exec httpd -f -p 3000 -h /www"]
