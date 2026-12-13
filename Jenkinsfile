pipeline {
    agent any

    environment {
        // Automatically mapped to ghcr.io based on docker-compose.yaml configuration
        DOCKER_REGISTRY = 'ghcr.io/femrek' 
        
        // env.TAG_NAME is automatically populated by Jenkins when a tag is built
        IMAGE_TAG = "${env.TAG_NAME}" 
        
        // Enable Docker BuildKit for advanced Dockerfile features like --mount
        DOCKER_BUILDKIT = '1'
    }

    stages {
        stage('CI Pipeline') {
            stages {
                stage('Test logger_gateway') {
                    when {
                        anyOf {
                            changeset "logger_gateway/**"
                            changeset "Jenkinsfile"
                        }
                    }
                    steps {
                        script {
                            echo 'Running logger_gateway unit tests...'
                            sh 'cd logger_gateway && cargo test'
                        }
                    }
                }

                stage('Test validation_worker') {
                    when {
                        anyOf {
                            changeset "validation_worker/**"
                            changeset "Jenkinsfile"
                        }
                    }
                    steps {
                        script {
                            echo 'Running validation_worker unit and integration tests...'
                            sh 'cd validation_worker && cargo test'
                        }
                    }
                }

                stage('Test auth_worker') {
                    when {
                        anyOf {
                            changeset "auth_worker/**"
                            changeset "Jenkinsfile"
                        }
                    }
                    steps {
                        script {
                            echo 'Running auth_worker unit tests...'
                            sh 'cd auth_worker && cargo test'
                        }
                    }
                }

                stage('Test E2E') {
                    when {
                        anyOf {
                            changeset "logger_gateway/**"
                            changeset "validation_worker/**"
                            changeset "auth_worker/**"
                            changeset "docker/**"
                            changeset "e2e/**"
                            changeset "mobile/remote_logging/**"
                            changeset "mobile/flutter_remote_logging/**"
                            changeset "Jenkinsfile"
                        }
                    }
                    steps {
                        script {
                            echo 'Running full-stack E2E tests (backend + flutter_remote_logging)...'
                            sh 'cargo test --test e2e_test --manifest-path e2e/Cargo.toml -- --nocapture'
                        }
                    }
                }
            }
        }

        stage('Verify Tag') {
            when {
                buildingTag()
            }
            steps {
                script {
                    echo "Building Docker images for tag: ${env.TAG_NAME}"
                }
            }
        }

        stage('Build Docker Images') {
            when {
                buildingTag()
            }
            steps {
                script {
                    // Build logger_gateway from its context and Dockerfile
                    echo "Building logger_gateway image..."
                    gatewayImage = docker.build("${DOCKER_REGISTRY}/logger_gateway:${IMAGE_TAG}", "-f logger_gateway/Dockerfile logger_gateway")
                    
                    // Build validation_worker from its context and Dockerfile
                    echo "Building validation_worker image..."
                    workerImage = docker.build("${DOCKER_REGISTRY}/validation_worker:${IMAGE_TAG}", "-f validation_worker/Dockerfile validation_worker")

                    // Build logger_admin from its context and Dockerfile
                    echo "Building logger_admin image..."
                    adminImage = docker.build("${DOCKER_REGISTRY}/logger_admin:${IMAGE_TAG}", "-f logger_admin/Dockerfile logger_admin")

                    // Build auth_worker from its context and Dockerfile
                    echo "Building auth_worker image..."
                    authWorkerImage = docker.build("${DOCKER_REGISTRY}/auth_worker:${IMAGE_TAG}", "-f auth_worker/Dockerfile auth_worker")
                }
            }
        }

        stage('Push Docker Images') {
            when {
                buildingTag()
            }
            steps {
                script {
                    // Provide the Jenkins credential ID 'github-credentials' matching your GHCR config
                    docker.withRegistry('https://ghcr.io', 'github-general-pat') {
                        gatewayImage.push()
                        gatewayImage.push('latest')
                        
                        workerImage.push()
                        workerImage.push('latest') 

                        adminImage.push()
                        adminImage.push('latest')

                        authWorkerImage.push()
                        authWorkerImage.push('latest')
                    }
                }
            }
        }
    }
    
    post {
        always {
            script {
                // Only clean up images if a tag was built and images were generated
                if (env.TAG_NAME) {
                    sh "docker rmi ${env.DOCKER_REGISTRY}/logger_gateway:${env.IMAGE_TAG} || true"
                    sh "docker rmi ${env.DOCKER_REGISTRY}/validation_worker:${env.IMAGE_TAG} || true"
                    sh "docker rmi ${env.DOCKER_REGISTRY}/logger_admin:${env.IMAGE_TAG} || true"
                    sh "docker rmi ${env.DOCKER_REGISTRY}/auth_worker:${env.IMAGE_TAG} || true"
                }
            }
        }
    }
}
