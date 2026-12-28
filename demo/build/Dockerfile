FROM alpine AS site
ARG GREETING=Hello
WORKDIR /site
COPY site .
RUN sed -i "s/GREETING/$GREETING/" index.html

FROM nginx:alpine
COPY --from=site /site /usr/share/nginx/html
