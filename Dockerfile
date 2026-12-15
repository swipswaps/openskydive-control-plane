FROM python:3.12-slim
WORKDIR /app
COPY backend/server.py /app/server.py
RUN mkdir -p /data
EXPOSE 8787
CMD ["python3", "/app/server.py"]
