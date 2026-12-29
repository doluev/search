FROM mcr.microsoft.com/playwright/python:v1.64.1-noble
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 CACHE_DB=/data/cache.sqlite3
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt && mkdir -p /data && chown pwuser:pwuser /data
COPY server.py series_metadata.py recommendations.py pair.html bot.py ./
USER pwuser
EXPOSE 5000
HEALTHCHECK --interval=30s --timeout=5s --start-period=15s CMD python -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:5000/health', timeout=3).close()"
CMD ["gunicorn","server:app","--workers","1","--threads","4","--worker-class","gthread","--timeout","90","--bind","0.0.0.0:5000"]
